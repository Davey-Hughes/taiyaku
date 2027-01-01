use crate::layout::{Document, SOURCE, Wordmark};
use leptos::prelude::*;

const FULL_TEXT: &str = "https://github.com/Davey-Hughes/taiyaku/blob/main/LICENSE";
const SCAN: &str = "https://dl.ndl.go.jp/info:ndljp/pid/1717943";
const CAT: &str = "https://www.aozora.gr.jp/cards/000148/files/789_14547.html";

/// The works the app lists on its own licence page, one `name | licence` a line, with
/// taiyaku itself first. `tests/app.rs` writes the file and checks it against the app.
const WORKS: &str = include_str!("../assets/app-licences.txt");

/// The packages this server is built from. `tests/licences.rs` writes the file and checks
/// it against `Cargo.lock`.
const CRATES: &str = include_str!("../assets/crates.txt");

/// The fonts the page is set in, with the copyright line of each from `assets/OFL.txt`.
const FONTS: [(&str, &str); 2] = [
    (
        "Shippori Mincho B1",
        "Copyright 2021 The Shippori Mincho Project Authors",
    ),
    (
        "Zen Kaku Gothic New",
        "Copyright 2022 The Zen Project Authors",
    ),
];

fn works() -> impl Iterator<Item = (&'static str, &'static str)> {
    WORKS.lines().filter_map(|line| line.split_once(" | "))
}

/// The packages are the lines before the first blank one.
fn crate_count() -> usize {
    CRATES
        .lines()
        .skip_while(|line| !line.is_empty())
        .skip(1)
        .take_while(|line| !line.is_empty())
        .count()
}

#[component]
pub(crate) fn LicencePage() -> impl IntoView {
    let (_, licence) = works().next().expect("taiyaku is the first work");
    view! {
        <Document
            title="Licences: taiyaku"
            description="The licences of taiyaku, of what it includes, and of this site."
            path="/licence"
            class="text"
        >
            <header>
                <a href="/" aria-label="taiyaku, home">
                    <Wordmark />
                </a>
            </header>
            <main>
                <h1>"Licences"</h1>
                <section>
                    <h2>"taiyaku"</h2>
                    <p>
                        "Copyright Davey Hughes and contributors. Free software under the GNU General Public License, version 3 or any later version ("
                        <span class="unbroken">{licence}</span> ")."
                    </p>
                    <ul>
                        <li>"Use it for any purpose, and change it as you like."</li>
                        <li>
                            "Share it, changed or not, under the same licence and with its source."
                        </li>
                        <li>"It comes with no warranty."</li>
                    </ul>
                    <ul class="links">
                        <li>
                            <a href=FULL_TEXT>"Full licence"</a>
                        </li>
                        <li>
                            <a href=SOURCE>"Source"</a>
                        </li>
                    </ul>
                </section>
                <section>
                    <h2>"Fonts and libraries in taiyaku"</h2>
                    <p>
                        "The ones on the app’s own licence page, which shows each licence in full: /about/licence on your server."
                    </p>
                    <table>
                        <thead>
                            <tr>
                                <th scope="col">"Work"</th>
                                <th scope="col">"Licence"</th>
                            </tr>
                        </thead>
                        <tbody>
                            {works()
                                .skip(1)
                                .map(|(name, licence)| {
                                    view! {
                                        <tr>
                                            <td>{name}</td>
                                            <td>{licence}</td>
                                        </tr>
                                    }
                                })
                                .collect_view()}
                        </tbody>
                    </table>
                </section>
                <section>
                    <h2>"This site"</h2>
                    <dl>
                        <dt>"Code"</dt>
                        <dd>{env!("CARGO_PKG_LICENSE")}</dd>
                        <ReadingSamples />
                        <dt>"Fonts"</dt>
                        <dd>
                            {FONTS
                                .map(|(name, copyright)| {
                                    view! { <p>{format!("{name}. {copyright}.")}</p> }
                                })
                                .collect_view()} <p>
                                "Both under the "
                                <a href="/assets/OFL.txt">"SIL Open Font License 1.1"</a> "."
                            </p>
                        </dd>
                        <dt>"Software"</dt>
                        <dd>
                            {format!("{} open-source Rust packages, ", crate_count())}
                            <a href="/assets/crates.txt">"listed with their licences"</a> "."
                        </dd>
                    </dl>
                </section>
            </main>
        </Document>
    }
}

#[component]
fn ReadingSamples() -> impl IntoView {
    view! {
        <dt>"Artwork"</dt>
        <dd>
            <cite lang="ja">"正チャンの其後"</cite>
            " (Sho-chan no Sonogo), page 6, written by Shosei Oda and drawn by Katsuichi Kabashima, published in 1926. Public domain: Oda died in 1967 and Kabashima in 1965. From "
            <a href=SCAN>"the scan at Japan’s National Diet Library"</a>
            ". The Japanese is the book’s own lettering. The English was translated and lettered for this site."
        </dd>
        <dt>"Book excerpt"</dt>
        <dd>
            <a href=CAT lang="ja"><cite>"吾輩は猫である"</cite></a>
            " (I Am a Cat) by Natsume Soseki. The opening appeared in 1905. The Japanese text is in the public domain and comes from Aozora Bunko. The English translation was made for this site."
        </dd>
    }
}
