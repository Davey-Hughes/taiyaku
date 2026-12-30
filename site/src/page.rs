use crate::{
    layout::{Document, SOURCE, Wordmark},
    licence::LicencePage,
    privacy::PrivacyPage,
    support::SupportPage,
};
use leptos::prelude::*;

const SERVER_GUIDE: &str = "https://github.com/Davey-Hughes/taiyaku/blob/main/docs/guide/server.md";

/// The home page, a whole document.
#[must_use]
pub fn render_home() -> String {
    render_document(|| view! { <HomePage /> })
}

/// The licence page, a whole document.
#[must_use]
pub fn render_licence() -> String {
    render_document(|| view! { <LicencePage /> })
}

/// The privacy policy of the app and the site, a whole document.
#[must_use]
pub fn render_privacy() -> String {
    render_document(|| view! { <PrivacyPage /> })
}

/// The support page, a whole document.
#[must_use]
pub fn render_support() -> String {
    render_document(|| view! { <SupportPage /> })
}

/// The page for an address that does not exist, a whole document.
#[must_use]
pub fn render_not_found() -> String {
    render_document(|| view! { <NotFoundPage /> })
}

/// Renders a page to HTML. `view!` has no doctype, and without one a browser falls back
/// to quirks mode, so it goes in front here.
fn render_document<V: IntoView>(page: impl FnOnce() -> V) -> String {
    let html = Owner::new().with(|| page().into_view().to_html());
    format!("<!DOCTYPE html>{html}")
}

#[component]
fn HomePage() -> impl IntoView {
    view! {
        <Document
            title="taiyaku: read the same page in two editions"
            description="A manga, comic and ebook reader for your own collection. Swap between two editions of a page without losing your place."
            class="home"
        >
            <header>
                <Wordmark />
            </header>
            <main>
                <div class="pitch">
                    <h1>"Read the same page in two editions."</h1>
                    <p class="lead">
                        "Switch between editions in any language without losing your place."
                    </p>
                </div>
                <Swap />
                <dl class="facts">
                    <div>
                        <dt>"Pages that line up"</dt>
                        <dd>
                            "Extra pages in one edition don’t throw it off, and you can correct any pair by hand."
                        </dd>
                    </div>
                    <div>
                        <dt>"What you already have"</dt>
                        <dd>"Manga, comics and books in CBZ, CBR, PDF and EPUB."</dd>
                    </div>
                    <div>
                        <dt>"Your own server"</dt>
                        <dd>
                            "Host it yourself and read in your browser. "
                            <a class="unbroken" href="/demo">
                                "Try the demo"
                            </a> "."
                        </dd>
                    </div>
                    <div>
                        <dt>"iPhone and iPad app"</dt>
                        <dd>"Coming soon. Also reads from OPDS servers, such as Komga and Stump."</dd>
                    </div>
                </dl>
                <div class="actions">
                    <a class="button" href=SERVER_GUIDE>
                        "Run your own server"
                    </a>
                </div>
            </main>
            <footer>
                <ul class="links">
                    <li>
                        <a href=SOURCE>"Source"</a>
                    </li>
                    <li>
                        <a href="/licence">"Licence"</a>
                    </li>
                    <li>
                        <a href="/privacy">"Privacy"</a>
                    </li>
                    <li>
                        <a href="/support">"Support"</a>
                    </li>
                    <li>"Guides coming soon"</li>
                </ul>
            </footer>
        </Document>
    }
}

/// One comic in two editions, stacked, with a switch between them that is only CSS. The
/// inputs come first and beside the frame because the style sheet reaches the pictures
/// from the chosen input, which it can only do forwards and among siblings.
///
/// `autocomplete="off"` keeps a reload from bringing back an earlier choice.
/// `decoding="sync"` keeps the first switch from showing an empty frame while the hidden
/// picture is decoded.
#[component]
fn Swap() -> impl IntoView {
    view! {
        <figure class="swap">
            <fieldset>
                <legend class="visually-hidden">"Edition"</legend>
                <input type="radio" name="edition" id="edition-en" autocomplete="off" checked />
                <label for="edition-en">"English"</label>
                <input type="radio" name="edition" id="edition-ja" autocomplete="off" />
                <label for="edition-ja" lang="ja">
                    "日本語"
                </label>
                <div class="frame">
                    <img
                        class="picture-ja"
                        src="/assets/shochan-ja.webp"
                        width="1000"
                        height="1004"
                        decoding="sync"
                        lang="ja"
                        alt="漫画の一コマ。ポンポンのついた黄色い帽子の少年、正チャンが、ひげの小人とリスと一緒に野道を歩いている。正チャンが言う。「キレイナトコロダ」リスが言う。「チイサイケレドナカナカハヤイ」"
                    />
                    <img
                        class="picture-en"
                        src="/assets/shochan-en.webp"
                        width="1000"
                        height="1004"
                        decoding="sync"
                        alt="A comic panel. Sho-chan, a boy in a yellow hat with a pompom, walks along a path with a bearded gnome and a squirrel. Sho-chan says: “What a lovely place!” The squirrel says: “He’s little, but quick!”"
                    />
                </div>
            </fieldset>
            <figcaption>
                "Sho-chan by Shosei Oda and Katsuichi Kabashima, 1926."
            </figcaption>
        </figure>
    }
}

#[component]
fn NotFoundPage() -> impl IntoView {
    view! {
        <Document title="Page not found: taiyaku">
            <main class="not-found">
                <h1>"Page not found"</h1>
                <p>
                    <a href="/">"Go to the home page"</a>
                </p>
            </main>
        </Document>
    }
}
