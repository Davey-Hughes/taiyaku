use crate::{
    layout::{Document, SOURCE, Wordmark},
    licence::LicencePage,
    privacy::PrivacyPage,
    support::SupportPage,
};
use leptos::prelude::*;

const SERVER_GUIDE: &str = "https://github.com/Davey-Hughes/taiyaku/blob/main/docs/guide/server.md";
pub(crate) const DEMO: &str = "https://demo.taiyaku.app/";

/// The home page, a whole document.
#[must_use]
pub fn render_home() -> String {
    render_home_with_demo(DEMO.to_owned())
}

pub(crate) fn render_home_with_demo(demo: String) -> String {
    render_document(move || view! { <HomePage demo=demo /> })
}

/// The licence page, a whole document.
#[must_use]
pub fn render_licence() -> String {
    render_document(|| view! { <LicencePage /> })
}

/// The privacy policy of the app, the site and the public demo, a whole document.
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
fn HomePage(demo: String) -> impl IntoView {
    view! {
        <Document
            title="taiyaku: a server for ebooks, comics and manga"
            description="Host your own ebooks, comics and manga. taiyaku matches pages across editions of a comic or manga. For ebooks, you group translations with the original."
            class="home"
        >
            <header>
                <Wordmark />
            </header>
            <main>
                <div class="pitch">
                    <h1>"A server for ebooks, comics and manga."</h1>
                    <p class="lead">
                        <strong>"Host your own library."</strong>
                        " taiyaku matches comic and manga pages so you can switch between editions without losing your place."
                    </p>
                </div>
                <Swap />
                <dl class="facts">
                    <div>
                        <dt>"Compare editions"</dt>
                        <dd>
                            "Read the same passage or panels in different translations and in the original."
                        </dd>
                    </div>
                    <div>
                        <dt>"Your own server"</dt>
                        <dd>
                            "Open your library in a browser on your phone or computer. "
                            <a class="unbroken" href=demo target="_blank" rel="noopener">
                                "Try the demo"
                            </a> "."
                        </dd>
                    </div>
                    <div>
                        <dt>"iPhone and iPad"</dt>
                        <dd>
                            <strong>"Coming soon."</strong>
                            " The companion app will work with taiyaku, Komga, Stump and other OPDS servers."
                        </dd>
                    </div>
                </dl>
                <div class="actions">
                    <a class="button" href=SERVER_GUIDE target="_blank" rel="noopener">
                        "Set up your server"
                    </a>
                    <p>"Read your own CBZ, CBR, PDF and EPUB files."</p>
                </div>
            </main>
            <footer>
                <ul class="links">
                    <li>
                        <a href=SOURCE>"Source code"</a>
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

/// The inputs precede the frame so CSS can select its contents with a sibling combinator.
///
/// `autocomplete="off"` keeps a reload from bringing back an earlier choice.
/// `decoding="sync"` keeps the first switch from showing an empty frame while the hidden
/// picture is decoded.
#[component]
fn Swap() -> impl IntoView {
    view! {
        <figure class="swap">
            <fieldset>
                <legend class="visually-hidden">"Reading sample"</legend>
                <input type="radio" name="edition" id="edition-en" autocomplete="off" checked />
                <label for="edition-en">"English"</label>
                <input type="radio" name="edition" id="edition-ja" autocomplete="off" />
                <label for="edition-ja" lang="ja">
                    "日本語"
                </label>
                <input type="radio" name="edition" id="sample-text" autocomplete="off" />
                <label for="sample-text">
                    <span>"Text / "<span class="unbroken" lang="ja">"本文"</span></span>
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
                    <Excerpt />
                </div>
            </fieldset>
            <figcaption>
                <span class="comic-credit">
                    <span lang="en">"Sho-chan by Shosei Oda and Katsuichi Kabashima, 1926."</span>
                    <span lang="ja">"『正チャン』作：織田小星、画：樺島勝一（1926年）"</span>
                </span>
                <span class="book-credit">
                    <span>"I Am a Cat by Natsume Soseki, 1905."</span>
                    <span lang="ja">"『吾輩は猫である』夏目漱石（1905年）"</span>
                </span>
            </figcaption>
        </figure>
    }
}

#[component]
fn Excerpt() -> impl IntoView {
    view! {
        <div class="passage" role="radiogroup" aria-label="Page">
            <BookPage number=1>
                <Passage
                    en="I am a cat. I still have no name."
                    ja="吾輩は猫である。名前はまだ無い。"
                />
                <Passage
                    en="Where was I born? I haven’t the faintest idea. All I remember is mewing and mewing in a dim, damp place."
                    ja="どこで生れたかとんと見当がつかぬ。何でも薄暗いじめじめした所でニャーニャー泣いていた事だけは記憶している。"
                />
                <Passage
                    en="It was there that I first saw a human being. I learnt afterwards that he was a student, the most vicious breed of human there is."
                    ja="吾輩はここで始めて人間というものを見た。しかもあとで聞くとそれは書生という人間中で一番獰悪な種族であったそうだ。"
                />
                <Passage
                    en="Students, I’m told, sometimes catch us cats, boil us and eat us. I knew nothing of this at the time, so I wasn’t particularly frightened."
                    ja="この書生というのは時々我々を捕えて煮て食うという話である。しかしその当時は何という考もなかったから別段恐しいとも思わなかった。"
                />
            </BookPage>
            <BookPage number=2>
                <Passage
                    en="I only remember an odd sensation of floating as he took me in the palm of his hand and lifted me into the air."
                    ja="ただ彼の掌に載せられてスーと持ち上げられた時何だかフワフワした感じがあったばかりである。"
                />
                <Passage
                    en="Once I’d settled down a little in his palm, I looked up at his face. That, I suppose, was my first good look at a human being."
                    ja="掌の上で少し落ちついて書生の顔を見たのがいわゆる人間というものの見始であろう。"
                />
                <Passage
                    en="I still remember how peculiar he looked. For a start, his face, which ought to have been adorned with fur, was as smooth as a kettle."
                    ja="この時妙なものだと思った感じが今でも残っている。第一毛をもって装飾されべきはずの顔がつるつるしてまるで薬缶だ。"
                />
            </BookPage>
        </div>
    }
}

#[component]
fn BookPage(number: u8, children: Children) -> impl IntoView {
    let id = format!("p{number}");
    view! {
        <input type="radio" name="page" id=id.clone() autocomplete="off" checked=number == 1 />
        <label for=id>{number}</label>
        <div>{children()}</div>
    }
}

#[component]
fn Passage(en: &'static str, ja: &'static str) -> impl IntoView {
    view! {
        <blockquote>
            <p lang="en">{en}</p>
            <p lang="ja">{ja}</p>
        </blockquote>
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
