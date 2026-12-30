use crate::layout::{Contact, Document, Wordmark};
use leptos::prelude::*;

/// The day this text went live. Change it with the text.
const UPDATED: &str = "30 December 2026";

/// Who publishes the app, as the App Store shows it.
const PUBLISHER: &str = "Davey Hughes";

/// Each statement about the app has to be true of its code, in `clients/ios/`. The one about
/// holding a web link goes once O1057 is closed.
#[component]
pub(crate) fn PrivacyPage() -> impl IntoView {
    view! {
        <Document
            title="Privacy policy: taiyaku"
            description="What the taiyaku app for iOS and this site keep, send and receive."
            path="/privacy"
            class="text"
        >
            <header>
                <a href="/" aria-label="taiyaku, home">
                    <Wordmark />
                </a>
            </header>
            <main>
                <section>
                    <h1>"Privacy policy"</h1>
                    <p>"Last updated: " {UPDATED}</p>
                    <p>"This policy has a part for each of these, both published by " {PUBLISHER} ":"</p>
                    <ul>
                        <li>
                            <a href="#ios">"Taiyaku for iOS"</a>
                        </li>
                        <li>
                            <a href="#website">"The website taiyaku.app"</a>
                        </li>
                    </ul>
                </section>
                <IosApp />
                <section id="website">
                    <h2>"The website taiyaku.app"</h2>
                    <p>"The website sets no cookies and runs no scripts."</p>
                    <p>
                        "Visits go through Cloudflare, which sees your network address and what you ask for, and handles them under "
                        <a href="https://www.cloudflare.com/privacypolicy/">
                            "its own privacy policy"
                        </a>
                        ". Our server keeps a log of requests: the time, the page, your browser’s description of itself, and the page you came from. The network address in it is Cloudflare’s, not yours. The log is deleted after about five weeks. A separate log of errors can be kept longer."
                    </p>
                    <p>
                        "We also count page views. For each one we keep the time, the page, a shortened form of your network address, your browser’s description of itself and the page you came from, with no set end date."
                    </p>
                </section>
                <section>
                    <h2>"If you write to us"</h2>
                    <p>
                        "We get your email address and what you write, and use them only to answer you. Cloudflare receives the mail and forwards it to a Gmail mailbox, so Cloudflare and Google handle it too. We keep it until you ask us to delete it. You can ask for a copy of what we hold about you. In the EU or UK you can also complain to your data protection authority."
                    </p>
                </section>
                <section>
                    <h2>"Changes and contact"</h2>
                    <p>
                        "If this policy changes, the new text will be on this page with a new date. Questions: "
                        <Contact /> "."
                    </p>
                </section>
            </main>
        </Document>
    }
}

/// All that is said of the iOS app and of nothing else: an app for another system keeps and
/// asks for other things, and gets a part of its own.
#[component]
fn IosApp() -> impl IntoView {
    view! {
        <section id="ios">
            <h2>"Taiyaku for iOS"</h2>
            <p>
                "In short: the app sends us nothing about you or what you read. It has no ads, no analytics and no tracking. It talks to the servers you add."
            </p>
            <p>
                "If you have chosen in the iOS settings to share data with app developers, Apple may send us crash reports and usage figures. "
                <a href="https://www.apple.com/legal/privacy/">"Apple’s privacy policy"</a>
                " covers those."
            </p>
            <h3>"What it keeps on your device"</h3>
            <ul>
                <li>"The servers you add: their names and addresses."</li>
                <li>
                    "Your sign-in details for those servers, in the iOS Keychain. They stay on this device and do not sync through iCloud Keychain. When you sign in to a Taiyaku server with a user name and password, the app asks the server for a key and keeps the key, not the password. For an OPDS server it keeps the user name and password. If a key or password is part of the address itself, as some OPDS servers give you, it is kept with the address, outside the Keychain."
                </li>
                <li>
                    "The list of titles in your libraries, your reading positions and your settings."
                </li>
                <li>
                    "Books and comics you download or import."
                </li>
                <li>"A cache of covers and recently opened books."</li>
            </ul>
            <p>
                "A backup of your device can include all of this except downloaded books and the cache. The Keychain details in it work only on this device. A key or password inside an address works anywhere."
            </p>
            <h3>"Whom it talks to"</h3>
            <p>
                "The app connects to the servers you add: when you use it, when you open it (to refresh the library and send reading positions that are waiting), and in the background to finish a download or a refresh."
            </p>
            <p>
                "A server’s catalog can point to lists, covers or files on another server. The app fetches those too, without your sign-in details. That other server sees your device’s network address and what was asked for."
            </p>
            <p>
                "A book loads nothing from the internet by itself. If you tap a web link in a book, the page opens in a browser, and that website’s own policy applies. In a book from a Taiyaku server, holding a web link also loads that page, as a preview."
            </p>
            <p>
                "If a server’s address starts with http rather than https, what the app sends to it is not encrypted."
            </p>
            <h3>"What a server you add receives"</h3>
            <ul>
                <li>
                    "Your device’s network address, and the technical details iOS sends with any request, such as the app’s name and version."
                </li>
                <li>"Your sign-in details for that server."</li>
                <li>"Which lists, covers, pages and files the app asks for, and when."</li>
                <li>
                    "The words you search your library for, if the server has a search. A search of one library on an OPDS server stays on your device."
                </li>
            </ul>
            <p>"A Taiyaku server also receives:"</p>
            <ul>
                <li>"your reading positions, and what you mark as read or unread;"</li>
                <li>"your library groups and their order, when you change them;"</li>
                <li>
                    "your reading direction choices, with a random ID the app makes for that server;"
                </li>
                <li>
                    "when you sign in with a password, a name for the key: the one you type, or \"Taiyaku iPhone\" or \"Taiyaku iPad\"."
                </li>
            </ul>
            <p>
                "The app does not send reading positions to OPDS servers, and it never uploads files you import."
            </p>
            <p>
                "Whoever runs a server decides what it keeps and for how long. Ask them if you want something there deleted."
            </p>
            <h3>"Camera, photos and local network"</h3>
            <ul>
                <li>
                    <strong>"Camera: "</strong>
                    "used only when you choose to scan a QR code to add a server. The app reads the code and takes no photos or video."
                </li>
                <li>
                    <strong>"Photos: "</strong>
                    "used only when you choose Save to Photos for a picture in a book. The app can add pictures and cannot see the ones you have."
                </li>
                <li>
                    <strong>"Local network: "</strong>
                    "iOS asks before the app may connect to a server on your own network. The app does not search the network for devices."
                </li>
            </ul>
            <p>
                "You can turn each of these off at any time in the iOS Settings app, under Privacy & Security."
            </p>
            <h3>"Deleting your data"</h3>
            <ul>
                <li>
                    <strong>"A download or an import: "</strong>
                    "delete it in the app, and the app’s copy of the file is removed."
                </li>
                <li>
                    <strong>"A server: "</strong>
                    "delete the source, and the app removes its sign-in details, downloads, reading positions and cached covers and books from your device. Nothing on the server is deleted. A key the app got from a Taiyaku server stays valid until you remove it on that server."
                </li>
                <li><strong>"The cache: "</strong> "Settings > Clear Cache."</li>
                <li>
                    <strong>"Everything: "</strong>
                    "delete the app. iOS can keep Keychain items after an app is deleted, so delete your servers in the app first if you want the sign-in details gone."
                </li>
            </ul>
        </section>
    }
}
