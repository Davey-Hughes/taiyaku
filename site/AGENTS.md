# Working on the home page

The home page of taiyaku.app, which is no part of the app: a Cargo workspace of its own. [README.md](README.md) says how to run it and which environment variables it reads. The repository's own [AGENTS.md](../AGENTS.md) holds here too.

## Checks

Run all three in this directory before a commit. CI's `site` job runs the same ones, and `scripts/check-all.sh --local-only` runs none of them:

```sh
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
```

CI runs the tests with `cargo llvm-cov --locked --fail-under-lines 95`, so it also fails when less than 95% of the lines are covered ([docs/ci.md](../docs/ci.md), "The site's jobs"). With [cargo-llvm-cov](https://github.com/taiki-e/cargo-llvm-cov) installed, that command runs here in place of `cargo test`. Cover new code with a test; never lower the floor to let a change pass.

After a change to `Dockerfile`, `.dockerignore` or a dependency, also run `docker build -t taiyaku-site .`: CI builds the image only once the change is on `main`, and publishes it from there ([docs/ci.md](../docs/ci.md), "The site's jobs").

The Rust version is set in two places here, `Dockerfile` and `rust-toolchain.toml`, and is not the app's. Change them together: the image leaves the toolchain file out, for the reason given in `.dockerignore`, so nothing else keeps the two alike.

After a change to the page or its style sheet, look at it in Chromium, Firefox and WebKit, at 320 px wide and at desktop width. The tests read the HTML and the CSS but draw nothing. The home page has to fit the screen without scrolling at 1280 x 640 and up and on an iPad either way up. A phone may scroll down, but no width may scroll sideways.

## What comes from the app

The site looks like the taiyaku app and lists its licences. `tests/app.rs` holds it to the app's files in `../web/`:

- `assets/site.css` to the app's colours and fonts, and to its rules for the wordmark. When the app changes one, change it here by hand.
- `assets/app-licences.txt`, the works on the app's own licence page, and `assets/favicon.svg`. These are copies, because the image is built from this directory alone. After a change in the app, write them again:

```sh
UPDATE=1 cargo test --test app
```

A file of the app's that the test starts to read needs a rule in `scripts/ci-changes.mjs`.

`assets/crates.txt` lists the Rust packages in the server with their licences. `cargo test` fails when it no longer matches `Cargo.lock`. A package that comes without a licence text needs one in `licences/`, taken from its repository: the test names the package. After a change to a dependency, write the list again:

```sh
UPDATE=1 cargo test --test licences
```

## Layout

- `src/main.rs`: reads the environment, listens, and stops on SIGTERM or Ctrl-C
- `src/page.rs`: the home page's text and markup, and the 404 page
- `src/licence.rs`: the licence page
- `src/privacy.rs`: the privacy policy of the iOS app, the site and the public demo
- `src/support.rs`: the support page
- `src/layout.rs`: the document and the wordmark, which every page uses, and the support address
- `src/server.rs`: routes, headers and compression
- `src/assets.rs`: the embedded files. A new file in `assets/` is served only once it is listed here.
- `tests/site.rs`: requests against the router
- `tests/stopping.rs`: signals sent to the running binary
- `tests/app.rs`: the site against the app
- `tests/licences.rs`: the licence page against the site's own packages, fonts and artwork

## Rules for the page

- No `<script>`, JavaScript or WebAssembly. The `Content-Security-Policy` in `src/server.rs` blocks scripts, inline styles and anything from another host. `no-transform` in the pages' `Cache-Control` keeps Cloudflare from adding a script of its own.
- The HTML, the CSS, the fonts and both pictures stay under 400 KB (400 * 1024 bytes) together, uncompressed. `the_page_stays_light` checks it. `link-preview.jpg` is not counted: only an app that shows a shared link fetches it.
- Check every claim about taiyaku against its [README](../README.md) and [guides](../docs/guide), and one about the iPhone and iPad app against the [app's README](../clients/ios/README.md), before you write it. Delete a claim they do not support.
- taiyaku reads files people already have and supplies none; write the page that way. The home page mentions no price or trial. The privacy policy and the support page name the trial and the unlock, because people look for them there, but no price.
- The home page is an ad: a few short lines, quick to read, that fit on one desktop or tablet screen. On a phone the words, the switch and the whole picture fit on the first screen. Detail goes on a page of its own.
- The iOS app links to `/privacy` and `/support`, and its page on the App Store will, so both addresses stay. The policy has to be true of the app, the site, the public demo and what runs in front of them. A change to what the demo keeps, logs, backs up or stores in the browser changes the policy in the same pull request. After a change to any of them that a statement speaks of, change the policy and its date. The date, `UPDATED` in `src/privacy.rs`, is the day of the merge, which publishes the site: check it again right before merging. An app for another system gets a part of its own there, beside the iOS app's.
- Write an email address only with `Contact` in `src/layout.rs`, which keeps Cloudflare from replacing it with a script even without `no-transform`.
- The site is light only, whatever the device is set to. Its colours are the variables at the top of `assets/site.css`, with the names and the light values they have in the app. Write no colour anywhere else.

## Artwork and fonts

- The only artwork is one panel of 正チャンの其後 (*Sho-chan no Sonogo*, 1926), which is in the public domain. Never add a manga cover or page that is still in copyright.
- Remake the pictures only with the commands in [art/README.md](art/README.md). Encode both alike, with the options given there: any difference in how they were encoded shows as a flicker when the page swaps them.
- The fonts are cut down to U+0020 to U+007E and U+2019, and Shippori Mincho B1 also has 対訳. A character outside those falls back to a system font, so check new text for one.
- After cutting Shippori Mincho B1 down again, set `maxZones` in its `maxp` table to 1. The original has 0, which Firefox warns about.
