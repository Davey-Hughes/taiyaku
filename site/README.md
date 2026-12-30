# The home page

The home page of [taiyaku](../README.md), made for [taiyaku.app](https://taiyaku.app). It is a program of its own, and the app neither contains nor needs it.

The page shows the swap on a panel of a 1926 Japanese comic, *Sho-chan no Sonogo*, in English and in Japanese. The switch is two radio buttons and a few lines of CSS: the page has no JavaScript.

A small Rust server renders the page once, when it starts, with [Leptos](https://leptos.dev/), and serves it from memory with [Axum](https://github.com/tokio-rs/axum). The style sheet, fonts and pictures are built into the binary.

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

"Try the demo" needs no setting: it goes to the `demo` subdomain of the domain the site is asked for, so on taiyaku.app it goes to `https://demo.taiyaku.app/`. A proxy in front has to pass the `Host` header on unchanged. At an IP address there is no such subdomain, and the link is a 404.

## The artwork

The panel is from page 6 of 正チャンの其後 (*Sho-chan no Sonogo*, 1926), written by Shosei Oda and drawn by Katsuichi Kabashima, from [the scan at Japan's National Diet Library](https://dl.ndl.go.jp/info:ndljp/pid/1717943). The Japanese is the book's own lettering, and the English was made for this site. [`art/README.md`](art/README.md) says how both pictures are made.

## Licences

The site's own page at `/licence` covers these and taiyaku's.

- The code is under [GPL-3.0-or-later](../LICENSE).
- The artwork is in the public domain.
- The fonts, Shippori Mincho B1 and Zen Kaku Gothic New, are under the [SIL Open Font License 1.1](assets/OFL.txt).
- The Rust packages in the server are in [`assets/crates.txt`](assets/crates.txt), each with its licence.
