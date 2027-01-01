use crate::layout::{Contact, Document, SOURCE, Wordmark};
use leptos::prelude::*;

const ISSUES: &str = "https://github.com/Davey-Hughes/taiyaku/issues";
const GUIDES: &str = "https://github.com/Davey-Hughes/taiyaku/tree/main/docs/guide";

/// Apple wants an address here that reaches a person, and an issue on GitHub needs an account.
#[component]
pub(crate) fn SupportPage() -> impl IntoView {
    view! {
        <Document
            title="Support: taiyaku"
            description="Help with the taiyaku app for iOS, and with running your own server."
            path="/support"
            class="text"
        >
            <header>
                <a href="/" aria-label="taiyaku, home">
                    <Wordmark />
                </a>
            </header>
            <main>
                <section>
                    <h1>"Support"</h1>
                    <p>
                        "Help with the Taiyaku app for iOS, and with running your own server."
                    </p>
                    <dl>
                        <dt>"Email"</dt>
                        <dd>
                            <Contact />
                        </dd>
                        <dt>"GitHub"</dt>
                        <dd>
                            <a href=ISSUES>"Report a problem or ask for a feature"</a>
                            ". Anyone can read what is written there."
                        </dd>
                    </dl>
                    <p>
                        "Say what you did, what happened, and the app’s version, which is in Settings > About. For a problem with an OPDS server, open Sources, hold the server’s name, choose Info, and add screenshots of all its rows. Cover the server’s name and any address in them. Never send a password or an API key."
                    </p>
                </section>
                <section>
                    <h2>"Common questions"</h2>
                    <h3>"What do I need to use the app?"</h3>
                    <p>
                        "Books or comics of your own: on a Taiyaku server, on an OPDS server such as Komga or Stump, or as CBZ, ZIP or EPUB files on your device. The app comes with none."
                    </p>
                    <h3>"How do I add a Taiyaku server?"</h3>
                    <p>
                        "In Sources, tap Add Taiyaku Server. Type its address and sign in, or tap Scan QR Code. To get a code, make a new key on your server’s Account page, under API keys."
                    </p>
                    <h3>"How do I add an OPDS server?"</h3>
                    <p>
                        "In Sources, tap Add OPDS Server. Enter the address of the server’s OPDS catalog, and your user name and password if it needs them."
                    </p>
                    <h3>"The app cannot reach the server on my own network."</h3>
                    <p>
                        "iOS asks once whether Taiyaku may use your local network, and the first try can fail even if you allow it. Try again. If you did not allow it, turn Taiyaku on in the iOS Settings app, under Privacy & Security > Local Network."
                    </p>
                    <h3>"Does the address have to start with https?"</h3>
                    <p>
                        "No, http works too. Your password or key and what you read then travel unencrypted, so use http only on a network you trust."
                    </p>
                    <h3>"How do I import a file?"</h3>
                    <p>
                        "In Sources, tap Import Local Books & Comics. The app makes a copy and leaves your file as it is."
                    </p>
                    <h3>"I have bought the unlock, or have a code. Why is the app locked?"</h3>
                    <p>
                        "Tap Restore Purchases if you have bought it, or Redeem Code if you have a code. Both are in Settings, under Trial and Unlock, and on the screen that offers the unlock. Use the Apple Account that bought the unlock on each of your devices."
                    </p>
                    <h3>"How do I get a refund?"</h3>
                    <p>
                        "Only Apple can give one. Ask at "
                        <a href="https://reportaproblem.apple.com/">"reportaproblem.apple.com"</a>
                        "."
                    </p>
                    <h3>"I built the app from its source code. Where is the trial?"</h3>
                    <p>
                        "It has none, and no unlock and no lock either. It opens every book."
                    </p>
                    <h3>"How do I delete my data?"</h3>
                    <p>
                        "Delete a source in Sources, and its downloads, reading positions and sign-in details go from your device. Nothing on the server is deleted. The "
                        <a href="/privacy">"privacy policy"</a> " has the details."
                    </p>
                </section>
                <section>
                    <h2>"Running a server"</h2>
                    <p>
                        "Start with " <a href=GUIDES>"the guides"</a> ", beside "
                        <a href=SOURCE>"the source"</a> "."
                    </p>
                </section>
            </main>
        </Document>
    }
}
