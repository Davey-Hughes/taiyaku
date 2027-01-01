# The home page

The home page of [taiyaku](../README.md), made for [taiyaku.app](https://taiyaku.app). It is a program of its own, and the app neither contains nor needs it.

Choose **English** or **日本語** to see a panel from the 1926 comic *Sho-chan no Sonogo* in either language. Choose **Text** to read the opening of *I Am a Cat* in two pages. Select a page number below the excerpt, or focus the numbers and use the arrow keys. Each English passage appears beside the Japanese original, or above it on a narrow screen. The controls use HTML and CSS alone.

On tablets and desktops, the controls line up with the edges of the comic or excerpt. On a phone held sideways, choosing **Text** expands the excerpt across the screen. On phones and portrait tablets, the three feature descriptions sit below the reading sample, followed by **Set up your server**. Both the setup guide and **Try the demo** open in a new tab so you can keep your place.

A small Rust server renders the pages with [Leptos](https://leptos.dev/) at startup and serves them from memory with [Axum](https://github.com/tokio-rs/axum). It renders the home page again only when another domain needs its own demo link. The style sheet, fonts and pictures are built into the binary.

## Running it

With [rustup](https://rustup.rs/) installed, in this directory:

```sh
cargo run
```

The page is then at <http://127.0.0.1:4100>. Or, with Docker:

```sh
docker build -t taiyaku-site .
docker run --rm -p 127.0.0.1:8080:8080 taiyaku-site
```

That puts it at <http://127.0.0.1:8080>. `/healthz` answers `ok` while the server is up, and the image uses it as its health check.

One environment variable changes how it runs:

| Variable | Default | What it sets |
| --- | --- | --- |
| `SITE_ADDR` | `127.0.0.1:4100`, or `0.0.0.0:8080` in the image | The IP address and port to listen on. An empty value is an error, so leave it out to get the default. |

**Try the demo** links directly to the `demo` subdomain over HTTPS. For example, `site.example.org:4100` links to `https://demo.site.example.org/`. A proxy in front has to pass the `Host` header on unchanged. On taiyaku.app and in previews served at an IP address, the link goes to `https://demo.taiyaku.app/`. Bookmarks to `/demo` still redirect on named hosts.

## The reading samples

The panel is from page 6 of 正チャンの其後 (*Sho-chan no Sonogo*, 1926), written by Shosei Oda and drawn by Katsuichi Kabashima, from [the scan at Japan's National Diet Library](https://dl.ndl.go.jp/info:ndljp/pid/1717943). The Japanese is the book's own lettering, and the English was made for this site. [`art/README.md`](art/README.md) says how both pictures are made.

The passage opens Natsume Soseki’s *I Am a Cat* (吾輩は猫である). [Aozora Bunko](https://www.aozora.gr.jp/cards/000148/files/789_14547.html) supplies the Japanese text, first published in 1905. The English translation was made for this site.

## Licences

The site's own page at `/licence` covers these and taiyaku's.

- The code is under [GPL-3.0-or-later](../LICENSE).
- The artwork is in the public domain.
- The fonts, Shippori Mincho B1 and Zen Kaku Gothic New, are under the [SIL Open Font License 1.1](assets/OFL.txt).
- The Rust packages in the server are in [`assets/crates.txt`](assets/crates.txt), each with its licence.
