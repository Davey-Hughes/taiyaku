# Cross-client contracts

JSON fixtures in this directory record behavior that needs to agree across Taiyaku implementations, without code generation or runtime bundle loading. The table lists the test suites that currently read each fixture.

## Contracts

| File | Governs | Verified by |
| --- | --- | --- |
| `browse-terminology.json` | Sidebar heading, series volume count labels, book edition count labels, volume numbers, place words, Continue captions and series read-count words. | Web `web/tests/contracts.test.ts` reads every section. iOS `AppUITests` reads every section. |
| `library-search.json` | Multilingual substring matches, character width, spacing, punctuation and literal symbol queries | Rust `taiyaku-library` and iOS `AppUITests` check matches; Web `web/tests/contracts.test.ts` checks the query and library sent to the server |
| `library-search-ranking.json` | Deterministic 10-tier match ranking, field-priority and natural numeric tie-breaking, and interleaved `order` wire decoding/fallback | Rust `taiyaku-library` checks the ranking vectors in `library-search-ranking.json`, while `taiyaku-serve` checks HTTP `order` serialization on its API fixture; Web `web/tests/contracts.test.ts` checks wire-order tile ordering; iOS `AppUITests` checks non-alias ranking and wire-order decoding |
| `reader-palette.json` | Ink dark-chrome RGB tokens and shared book page palettes (Sepia background + ink) | Web `web/tests/contracts.test.ts`; iOS `TaiyakuDesignTests` and `CoreModelsTests` |
| `cover-geometry.json` | Cover aspect ratio (`2:3`) and responsive cover long edges (`256`, `512`, `768`), and the reading-progress line at a cover's foot (`readLine`: `height` 2 px, a `edge` 1 px shadow above it, a `minFill` of 4 px, and a track of the page colour at `trackMix` percent) | Rust `crates/taiyaku-serve` (`cover::tests`) reads the long edges; Web `web/tests/contracts.test.ts` reads the aspect ratio, the long edges and `readLine`, which it checks against `library.css`'s `.read-line`; iOS `TaiyakuDesignTests` reads the aspect ratio, the long edges and `readLine` |
| `connect-payload.json` | `taiyaku://connect` QR / deep-link URI encoding, normalization, and rejection cases | Web `web/tests/contracts.test.ts`; iOS `TaiyakuAPITests` |
| `mobile-server-auth.json` | Outgoing Basic Authorization headers: an API key uses an empty username, and username/password pairs use UTF-8 and keep colons in the password | iOS `TaiyakuAPITests` checks the headers sent by `TaiyakuClient` |
| `mobile-edition-switch.json` | Manga page correspondence and manual edition-switch targets, including split spreads, inverted and hub-composed paths, direct gaps that take precedence over the hub, and proportional fallback | iOS `TaiyakuAPITests` checks `EditionMapper.correspondence` and `EditionMapper.targetPage` |
| `progress-protocol.json` | Spread slot expansion (`rtl`/`ltr`) and EPUB revision strings (`epub-v1:<sha256>:<pages>`) | Rust `crates/taiyaku-core` (`slot::tests`), `crates/taiyaku-library` (`end_observation`); iOS `TaiyakuAPITests` |
| `reading-direction.json` | Account reading direction snapshot, typed writes (including explicit clears), the values of the `taiyaku-reading-direction` header, and invalid requests | Rust `crates/taiyaku-serve` (`reading_direction::tests`); Web `web/tests/readingDirection.test.ts` (the header); iOS `TaiyakuAPITests` (all but the header) |
| `library-arrangement.json` | An account's library arrangement as it reads (unplaced libraries at the end by name, hidden ones left out, empty groups kept) with the library status's order, and its saves: what each stores, the 409 that answers a stale base or a library not seen, and the copy of each rule's 400, the limit on a save's groups among them, with the bodies that answer the shape 400. Group ids are each account's own: the other account's group has the id the reader's next new group takes, and a save naming it before then answers `no group`; `saves.new_ids` says how a save's new ids follow from what is stored | Rust `crates/taiyaku-library` (`arrangement::tests`) and `crates/taiyaku-serve` (`library_arrangement::tests`); Web `web/tests/libraryArrangement.contract.test.ts` checks the sidebar's rows for each arrangement, the client's reading of each save's answer, and the copy of each rule's 400 but `no group`, which only the store can tell; iOS `CoreModelsTests` (`LibraryArrangementTests.swift`), `TaiyakuAPITests` (`LibraryArrangementAPITests.swift`, `TaiyakuAPITests.swift`) and `AppUITests` (`LibraryGroupTests.swift`, `LibraryArrangementEditorTests.swift`) |
| `book-japanese.json` | Japanese language-tag classification (`ja`/`jpn`/`und`), kana+kanji text heuristic, writing-direction options/labels (`Auto`/`Horizontal`/`Vertical`), and vertical resolution matrix | Web `web/tests/contracts.test.ts`; iOS `EPUBArchiveTests` and `CoreModelsTests` |
| `archive-pages.json` | Which archive entries are pages (image extensions, `__MACOSX`, dotfiles), the natural order of page paths and the names that tie in it, so a copy downloaded from a Taiyaku server lists the server's pages in the server's order | Rust `taiyaku-read` (`pages::tests`); iOS `ArchiveReaderTests` |
| `position-saves.json` | The wire shapes of a position save (`save`, `knew`, a `GET` answer, the empty refusal), the server's verdict on a save against the positions stored (`landed`, `write`, `refuse`), and the client's refusal classification (`ignore`, `acceptOnScreen`, `offer`, `resend`, `drop`) | Rust `crates/taiyaku-library` (`saves::tests`) checks the verdicts, `crates/taiyaku-serve` (`progress::tests`) the wire shapes; Web `web/tests/contracts.test.ts` checks the wire shapes and client refusal cases; iOS `TaiyakuAPITests` (`PositionSaveContractTests.swift`) checks the wire shapes and client refusal cases, and `AppUITests` (`ProgressServerStubContractTests.swift`) checks the server verdicts against `ProgressServerStub` |
| `book-appearance.json` | Book reader theme catalog (8 shared themes: IDs, labels, dark/light flags, background & ink RGB), shared page transitions (`slide`/`fade`/`instant`), and platform font catalogs (13 native iOS families, 12 bundled OFL web families) | Web `web/tests/contracts.test.ts`; iOS `CoreModelsTests` |
| `book-alignment-layout.json` | 3-edition hub-composed book alignment vectors: block spans, counterparts (including gap landing), aligned comparison rows, sentence maps, sentence spans, and interlinear translation grouping | Web `web/tests/contracts.test.ts`; iOS `TaiyakuAPITests` |
| `document-routes.json` | Authoritative inventory of web routes (`ssr` and `clientOnly`), SSR entry modules, admin-only flags, title font needs, and initial page reads | Web `web/tests/contracts.test.ts` and `web/tests/routeStability.browser.test.tsx`, consumed by `web/scripts/build-renderer.mjs`; Rust `crates/taiyaku-serve` (`document::tests` and `web_renderer::tests`) |
| `page-match.json` | The page matcher's thresholds (match score 0.45, blank deviation 20, landscape aspect 1, grey at 480 px) and generated page pairs whose scale and shift it must recover within tolerance, or refuse as weak, blank or landscape | Web `web/tests/contracts.test.ts` and `web/tests/pageMatch/matcher.test.ts`; iOS `ReaderEngineTests` (`PageMatcherTests.swift`) |

In a `browse-terminology.json` case, an absent optional field means `null`, or `false` for a boolean. `showRead` on a series read count defaults to `true`.

In `mobile-server-auth.json`, a null `username` means `secret` is an API key. Each row gives the full expected header value, including `Basic`.

In `mobile-edition-switch.json`, `page` and `target` are zero-based raw page indices within their respective editions, counted across members. Each switch starts from its own raw page, with no spread half carried over from an earlier switch. For an `exact` match, `target` is the mapped page. Switching to the same edition preserves the page. A `gap` is a page with no counterpart on an existing alignment path; `unaligned` means there is no usable path. For either, `target` gives the proportional fallback used for a manual switch.

`archive-pages.json` covers names alone. The iOS client also follows the server's zip reader on what an entry's headers say (its name's encoding, the Info-ZIP Unicode Path field, repeated names, the compression method, directories and links), which `ArchiveDirectoryTests` covers. These differences remain in a copy downloaded from a Taiyaku server. The last comes from the iOS client's own limit, the others from ZIPFoundation, which reads the archive there:

- The list ends at an encrypted entry, or at one whose local header cannot be read. The server leaves out the encrypted entry, lists the damaged one, and goes on to the pages after it.
- No page is listed when data precedes the archive and its offsets do not count it, or when the directory's offset is only in a ZIP64 end record that carries extra data. An archive whose comment holds an end record's signature may not open at all.
- A page that has a directory attribute, or a compression method other than stored or Deflate (bzip2, LZMA, Zstandard and others the server reads), is listed on both but does not load on iOS.
- An archive whose directory is larger than 64 MiB is listed by ZIPFoundation's own reading of the headers.

A local import or an OPDS download has no server's page numbers to keep, so its list differs by design: it adds HEIC pages, keeps every page of a repeated name, and leaves out a page that iOS cannot load.

## When to use a contract

Add or extend a contract when two or more platforms must agree on:
- User-facing terminology or formatting shared across clients.
- Shared palette tokens or layout geometry.
- Wire/URI/revision formats or deterministic classification/resolution algorithms.

Leave behavior platform-specific (no contract) when platforms intentionally diverge — for example, platform-specific margin step counts or saved-preference defaults tied to a single client's storage history.

## How each platform loads contracts

- **Web (`web/tests/contracts.test.ts`, and `web/tests/libraryArrangement.contract.test.ts` for `library-arrangement.json`):** reads `../../docs/contracts/<name>.json` via `node:fs` + `fileURLToPath(new URL(..., import.meta.url))` in the `node` Vitest project (`pnpm --dir web exec vitest run --project node tests/contracts.test.ts`).
- **iOS (`clients/ios/Packages/TaiyakuKit/Tests/`):** locates `docs/contracts/<name>.json` by walking parents from `#filePath` and fails loudly via `#require` if missing (`swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit`).
- **Rust (`crates/`):** embeds the JSON at compile time with `include_str!(".../docs/contracts/<name>.json")` (`cargo test`).

## Changing a contract

1. Update the JSON vector(s) in `docs/contracts/<name>.json`.
2. Update every platform that enforces that contract in the same change (or explicitly coordinate follow-up PRs before changing an existing vector).
3. Run the enforcing test suites on every affected platform before merging.
