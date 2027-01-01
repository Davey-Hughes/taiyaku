use crate::layout::{Contact, Document, Wordmark};
use leptos::prelude::*;

/// The day this text went live. Change it with the text.
const UPDATED: &str = "2 January 2027";

/// Who publishes the app, as the App Store shows it.
const PUBLISHER: &str = "Davey Hughes";

/// Each statement about the app has to be true of its code, in `clients/ios/`. One about the demo
/// has to be true of `crates/taiyaku-serve/`, `crates/taiyaku-library/`, `web/` and the server it
/// runs on, with the proxy in front of it and the server's backups.
#[component]
pub(crate) fn PrivacyPage() -> impl IntoView {
    view! {
        <Document
            title="Privacy policy: taiyaku"
            description="What the taiyaku app for iOS, this site and the public demo keep, send and receive."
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
                    <p>"This policy covers the following, all published by " {PUBLISHER} ":"</p>
                    <ul>
                        <li>
                            <a href="#ios">"Taiyaku for iOS"</a>
                        </li>
                        <li>
                            <a href="#website">"The website taiyaku.app"</a>
                        </li>
                        <li>
                            <a href="#demo">"The demo at demo.taiyaku.app"</a>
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
                        ". Our server keeps a log of requests: the time, the page, your browser’s description of itself and the page you came from. The network address in it is Cloudflare’s, not yours. The log is deleted after about five weeks, except for the copies in our backups. Error logs can be kept longer."
                    </p>
                    <p>
                        "We also count page views. For each one we keep the time, the page, a shortened form of your network address, your browser’s description of itself and the page you came from, with no set end date."
                    </p>
                </section>
                <Demo />
                <section>
                    <h2>"If you write to us"</h2>
                    <p>
                        "We get your email address and what you write, and use them only to answer you. Cloudflare forwards the mail to a Gmail mailbox, so Cloudflare and Google handle it too. We keep it until you ask us to delete it. You can ask for a copy of anything we hold about you, including from the demo, or ask us to delete it. In the EU or UK you can also complain to your data protection authority."
                    </p>
                </section>
                <section>
                    <h2>"Changes and contact"</h2>
                    <p>
                        "If this policy changes, the new text will be on this page with a new date. If you have questions, write to "
                        <Contact /> "."
                    </p>
                </section>
            </main>
        </Document>
    }
}

/// What the public demo keeps about a visitor, whom `--demo` gives a temporary account.
#[component]
fn Demo() -> impl IntoView {
    view! {
        <section id="demo">
            <h2>"The demo at demo.taiyaku.app"</h2>
            <p>
                "You can try the demo without giving a name, email address or password. Pressing Start reading makes a temporary account that only your browser can open."
            </p>
            <h3>"What we keep with the account"</h3>
            <ul>
                <li>
                    "What you save: your place in each book and when you last read it, what you mark as read, your notes, your reading direction choices and your library groups."
                </li>
                <li>"Your network address when you started."</li>
                <li>"Your browser’s description of itself."</li>
                <li>"When you started, and about when you last used the demo."</li>
            </ul>
            <p>
                "The address helps us protect the demo from spam, and we can keep it for a short time after the account is deleted."
            </p>
            <p>"Other visitors cannot see any of this, but we can."</p>
            <h3>"When the account is deleted"</h3>
            <p>
                "Signing out deletes the account and everything in it. Otherwise it is deleted about a day after you last use it, or sooner. Copies in our backups last longer."
            </p>
            <h3>"What is logged"</h3>
            <p>
                "Visits go through Cloudflare, which sees your network address and everything you read and save in the demo, and handles them under "
                <a href="https://www.cloudflare.com/privacypolicy/">"its own privacy policy"</a>
                "."
            </p>
            <p>
                "Our server also keeps a log of requests, even if you never press Start reading, with details such as the time, your network address, your browser’s description of itself and what you opened or searched for. Signing out does not delete the log. Most of it is deleted after several weeks, but copies in our backups last longer."
            </p>
            <h3>"What the demo stores in your browser"</h3>
            <p>
                "The demo sets two cookies: one signs you in, and the other remembers your browser’s language and how you want the library to look. Your browser can also keep your settings, unsaved notes, and details and pages of books you opened. Signing out deletes the sign-in cookie and the unsaved notes, and the rest can stay until you clear it."
            </p>
        </section>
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
                "Unless you sign in to our demo with it, the app sends us nothing about you or what you read. It has no ads, analytics or tracking. It talks to the servers you add and, if it has the trial and the unlock, to Apple about those."
            </p>
            <p>
                "If you chose in the iOS settings to share data with app developers, Apple may send us crash reports and usage figures. "
                <a href="https://www.apple.com/legal/privacy/">"Apple’s privacy policy"</a>
                " covers those."
            </p>
            <p>
                "If you test the app through TestFlight, Apple sends us crash reports and usage figures whatever that setting says, and any feedback you send through TestFlight. If we invited you by email, TestFlight also shows us the name and email address we used."
            </p>
            <p>
                "Only the App Store version and its test version on TestFlight have the free trial and the unlock, which opens books after the trial. A copy built from the source code has neither."
            </p>
            <h3>"What it keeps on your device"</h3>
            <ul>
                <li>"The names and addresses of the servers you add."</li>
                <li>
                    "Your sign-in details for those servers, in the iOS Keychain. They stay on this device and do not sync through iCloud Keychain. For a Taiyaku server the app keeps a key that the server gives it, not your password. For an OPDS server it keeps the user name and password. If a key or password is part of the address itself, as with some OPDS servers, it is kept with the address, outside the Keychain."
                </li>
                <li>
                    "The titles in your libraries, your reading positions, your settings and the date you last read a volume. With a Taiyaku server, that includes reading you did elsewhere."
                </li>
                <li>
                    "Books and comics you download or import."
                </li>
                <li>"A cache of covers and recently opened books."</li>
                <li>
                    "If the app has the trial and the unlock: when your trial began, and whether you own the unlock."
                </li>
            </ul>
            <p>
                "A backup of your device can include all of this except downloaded books and the cache. The Keychain details in it work only on this device, but a key or password inside an address works anywhere."
            </p>
            <h3>"What it connects to"</h3>
            <p>
                "The app connects to the servers you add while you use it, when you open it (to refresh the library and send waiting reading positions), and in the background (to finish a download or a refresh)."
            </p>
            <p>
                "A server’s catalog can point to lists, covers or files on another server. The app fetches those too, without your sign-in details, and the other server sees your device’s network address and what was asked for."
            </p>
            <p>
                "A book loads nothing from the internet by itself. If you tap a web link in one, it opens in a browser, and that website’s own policy applies."
            </p>
            <p>
                "If a server’s address starts with http rather than https, what the app sends to it is not encrypted."
            </p>
            <h3>"The trial and the unlock"</h3>
            <p>
                "If the app has the trial and the unlock, it asks Apple whether your Apple Account has started the trial or bought the unlock, and what the unlock costs. When you start the trial, buy or restore the unlock, or redeem a code, Apple handles that and any payment under "
                <a href="https://www.apple.com/legal/privacy/">"its privacy policy"</a>
                ". The app never sees how you pay. It tells Apple nothing about your servers or what you read, and does not tell us or your servers about the trial or the unlock."
            </p>
            <p>
                "Apple shows us sales figures for the trial and the unlock, such as how many there were on a day and in which country. They do not say who you are, but if we gave you a code ourselves, we may be able to tell from them that you used it."
            </p>
            <h3>"What a server you add receives"</h3>
            <ul>
                <li>
                    "Your device’s network address, and the technical details iOS sends with any request, such as the app’s name and version."
                </li>
                <li>"Your sign-in details for that server."</li>
                <li>"Which lists, covers, pages and files the app asks for, and when."</li>
                <li>
                    "The words you search your library for, if the server has a search. A search of one library on an OPDS server stays on your device. If you browse a source live, every search on its page goes to its server, whatever tab is open."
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
                "Whoever runs a server decides what it keeps and for how long, so ask them if you want something there deleted."
            </p>
            <h3>"Camera, photos and local network"</h3>
            <ul>
                <li>
                    <strong>"Camera: "</strong>
                    "used only when you choose to scan a QR code to add a server. The app takes no photos or video."
                </li>
                <li>
                    <strong>"Photos: "</strong>
                    "used only when you choose Save to Photos for a picture in a book. The app can add pictures but cannot see the ones you have."
                </li>
                <li>
                    <strong>"Local network: "</strong>
                    "iOS asks before the app may connect to a server on your own network. The app does not search the network for devices."
                </li>
            </ul>
            <p>
                "You can turn each of these off in the iOS Settings app, under Privacy & Security."
            </p>
            <h3>"Deleting your data"</h3>
            <ul>
                <li>
                    <strong>"A download or an import: "</strong>
                    "delete it in the app, and the app’s copy of the file is removed."
                </li>
                <li>
                    <strong>"A server: "</strong>
                    "delete the source, and the app removes its sign-in details, downloads, reading positions and dates, and cached covers and books from your device. Nothing on the server is deleted, and a key from a Taiyaku server stays valid until you remove it there."
                </li>
                <li><strong>"The cache: "</strong> "choose Settings > Clear Cache in the app."</li>
                <li>
                    <strong>"Everything: "</strong>
                    "delete the app. iOS can keep Keychain items after that, so if you want the sign-in details gone, delete your servers in the app first. Apple keeps its own record of the trial and the unlock, so the app finds them again if you reinstall it."
                </li>
            </ul>
        </section>
    }
}
