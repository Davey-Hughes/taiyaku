# taiyaku

Read the same manga page in two editions at once.

`taiyaku` pairs up two editions of the same volume — the Japanese original and
an English translation, say — and lets you swap between them without losing
your place. Press a key and the page in front of you becomes the original.
Press it again and you're back.

Taiyaku is a reader for your personal collection. On
[iPhone and iPad](clients/ios/README.md), import your own files or connect to
your Taiyaku or OPDS server. No manga, books or preconfigured catalogues are
included.

The name is 対訳 (*taiyaku*), the Japanese term for a bilingual parallel-text
edition where the original and its translation sit facing each other.

![The library page in taiyaku, in the dark theme: a grid of manga covers, each with its series title and volume count](https://daveyhughes.com/readme/taiyaku/library-dark.webp)

> **Status: the aligner works, and so does the reader.**
> `taiyaku align` pairs two editions and writes a sidecar, measured against eleven
> series; `taiyaku serve` hands an HTTP client that sidecar, its pages and a reading
> position, from local disk or a Stump instance; and the browser reader draws them —
> single-page, two-page and continuous-scroll modes, a swap between editions that
> never loses your place, hand corrections written back into the sidecar, and notes
> written on the original that stay readable while you read the English. What is built,
> what is known broken, and what comes next are in
> [`docs/status.md`](docs/status.md).

## The problem

Two editions of the same volume never line up page-for-page. A Japanese edition
usually follows the tankōbon, the collected volume; an English one is often
assembled chapter by chapter from the magazine run. Between any two you'll hit:

- a constant page offset from differing front matter
- credit pages, translator's notes and ads that only one side has
- double-page spreads joined in one edition and split in the other
- colour inserts present in one edition and greyscaled or dropped in the other

So "show me page 47 of the other edition" is not a lookup. It's an alignment
problem.

## The approach

Panel geometry is identical across editions — the artwork is the same artwork,
and only the text inside the bubbles differs. That makes page-to-page
similarity easy to measure with structural hashes that ignore high-frequency
text detail. The real work is *sequencing*: recovering a monotonic page
correspondence with insertions and deletions on both sides, which is a
well-understood dynamic-programming problem.

Alignment is computed once, offline, and written to a sidecar file that any
reader can consume. Three layers, each a superset of the last:

| Layer | Produces | Unlocks |
| ----- | -------- | ------- |
| **L0** | page ↔ page correspondence with gap markers | whole-page swap, side-by-side |
| **L1** | per-pair affine transform | zoom and pan preserved across a swap |
| **L2** | matched text regions | tap a bubble to see the original line |

L1 is the leverage point. Once you have a transform mapping one page onto its
counterpart, matching bubbles across editions stops being a matching problem
and becomes arithmetic on transformed centroids.

Written in Rust (edition 2024). The core compiles to WebAssembly, so the same
alignment and reading logic runs in the browser and, later, inside a native
shell.

## Getting started

On an x86-64 machine with Docker, the container image,
`ghcr.io/davey-hughes/taiyaku`, is the quickest way to run it: [Running it on a
server](docs/guide/server.md) gives a compose file and the first-start steps. If
there is no release yet, or the pull is refused, [build the image from a
clone](docs/guide/server.md#building-the-image-from-a-clone).

From a clone, with rustup, wasm-pack, Node and pnpm installed (the image
builds with Node 26 and pnpm 11.3.0), build the reader's WebAssembly module,
the web app and the `taiyaku` binary, then catalogue a directory and serve it:

```sh
./scripts/build-wasm.sh
pnpm -C web install --frozen-lockfile
pnpm -C web run build                    # the web app, into web/dist
cargo build --release -p taiyaku-cli     # target/release/taiyaku

target/release/taiyaku library scan --add /srv/manga
target/release/taiyaku library user promote <name>   # prompts for a password
target/release/taiyaku serve --addr 127.0.0.1:8484 --web web/dist
```

Then open `http://127.0.0.1:8484` and sign in. A plain `cargo build` reads no
RAR or PDF: the `rar-libarchive` and `pdf-hayro` features add them, as
[Building with RAR and PDF](docs/guide/files.md#building-with-rar-and-pdf)
explains.

## Documentation

| Guide | What it covers |
| --- | --- |
| [Running it on a server](docs/guide/server.md) | the container image and its compose file, the cache, reverse proxies, updates and roll-back |
| [Libraries and scanning](docs/guide/libraries.md) | turning directories into libraries, the Libraries screen, scan schedules, matching editions by page content, rules and proposals |
| [Serving and reading](docs/guide/reading.md) | `taiyaku serve`, importing and exporting sidecars, the web app |
| [Aligning editions](docs/guide/aligning.md) | `align`, `verify`, `lookup` and the other commands that make and check an alignment |
| [Dictionaries](docs/guide/dictionaries.md) | looking up words in books: where the entries come from, importing them, seeing it work |
| [Accounts and access](docs/guide/accounts.md) | the first account, API keys and OPDS, sharing some libraries, the Users screen |
| [Backups and restoring](docs/guide/backups.md) | `library backup`, the backups taken before a migration, restoring |
| [Supported files](docs/guide/files.md) | archives, RAR, PDF and page image formats |
| [The sidecar format](docs/sidecar.md) | what `taiyaku.json` records |
| [Status](docs/status.md) | what is built, what is known broken, and what comes next |
| [Contributing](CONTRIBUTING.md) | the gate, pull requests, the squash-merge rules and the terms a contribution comes in under |

## Design principles

**The sidecar is the product.** The alignment format is meant to be readable
by anything — this reader, [Komga](https://komga.org),
[Stump](https://stumpapp.dev), or something not written yet. The bespoke
reader here exists to prove the format is useful, not to become the only way
to use it.

**Wrong alignments must be visible and fixable.** Any automatic pairing gets
some pages wrong. An alignment you cannot inspect or correct is worse than
none, because it silently shows you the wrong page and you never find out. A
correction UI is part of the core, not a nice-to-have.

**Your library is not modified.** Archives are read, never rewritten.
Alignment lives beside them and can be deleted without loss.

There is exactly one exception, and it is opt-in twice over: the **ComicInfo
write-back** rewrites a work's archives to carry the metadata taiyaku holds.
It needs a per-account capability that no account has by default — not even an
administrator — and it is confirmed per work, against a list naming every file
it will rewrite and their total size. Nothing else in the product writes to
your library, and nothing does it as a side effect of saving something else.

## Contributing

`main` is linear and every change lands through a pull request as one squashed
commit. [CONTRIBUTING.md](CONTRIBUTING.md) gives the gate to run before
pushing, the rules for PR titles and descriptions, and the terms a
contribution comes in under, including the permission it gives the
maintainer for app-store builds.

## Licence

taiyaku is GPL-3.0-or-later. See [LICENSE](LICENSE). A contribution also gives
the maintainer a permission for app-store builds
([CONTRIBUTING.md](CONTRIBUTING.md#licensing-your-contribution)).

The fonts it ships are OFL-1.1: Shippori Mincho B1, Zen Kaku Gothic New, and
the marks subset cut from Zen Kaku Gothic New. A build with the
`rar-libarchive` feature (the container image is one) links libarchive, which
is BSD-2-Clause, with the exceptions its notice lists. A build with the
`pdf-hayro` feature (the container image is one too) compiles in hayro, which
is MIT or Apache-2.0 and which taiyaku takes under MIT, and two works hayro
carries, both BSD-3-Clause: the Foxit fonts, from PDFium, and Adobe's CMaps.
A build with the `avif-dav1d` feature (also in the container image) links
the BSD-2-Clause dav1d library to decode AVIF custom covers. JPEG covers and
resized reader pages honor AVIF rotation and mirroring.
The app's `/about/licence` shows each licence with its full text.
