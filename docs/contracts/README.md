# Cross-client contracts

Shared JSON fixtures in this directory keep Taiyaku Web (`web/`), iOS (`clients/ios/Packages/TaiyakuKit`), and the Rust server (`crates/`) aligned without code generation or runtime bundle loading. Each platform's existing test suite reads the JSON directly and asserts parity.

## Contracts

| File | Governs | Verified by |
| --- | --- | --- |
| `browse-terminology.json` | Sidebar heading, series volume count labels, book edition count labels, volume number formatting | Web `web/tests/contracts.test.ts`; iOS `AppUITests` |
| `library-search.json` | Multilingual substring matches, character width, spacing, punctuation and literal symbol queries | Rust `taiyaku-library` and iOS `AppUITests` check matches; Web `web/tests/contracts.test.ts` checks the query and library sent to the server |
| `reader-palette.json` | Ink dark-chrome RGB tokens and shared book page palettes (Sepia background + ink) | Web `web/tests/contracts.test.ts`; iOS `TaiyakuDesignTests` and `CoreModelsTests` |
| `cover-geometry.json` | Cover aspect ratio (`2:3`) and responsive cover long edges (`256`, `512`, `768`) | Rust `crates/taiyaku-serve` (`cover::tests`); Web `web/tests/contracts.test.ts`; iOS `TaiyakuDesignTests` |
| `connect-payload.json` | `taiyaku://connect` QR / deep-link URI encoding, normalization, and rejection cases | Web `web/tests/contracts.test.ts`; iOS `TaiyakuAPITests` |
| `progress-protocol.json` | Spread slot expansion (`rtl`/`ltr`) and EPUB revision strings (`epub-v1:<sha256>:<pages>`) | Rust `crates/taiyaku-core` (`slot::tests`), `crates/taiyaku-library` (`end_observation`); iOS `TaiyakuAPITests` |
| `book-japanese.json` | Japanese language-tag classification (`ja`/`jpn`/`und`), kana+kanji text heuristic, writing-direction options/labels (`Auto`/`Horizontal`/`Vertical`), and vertical resolution matrix | Web `web/tests/contracts.test.ts`; iOS `EPUBArchiveTests` and `CoreModelsTests` |
| `book-appearance.json` | Book reader theme catalog (8 shared themes: IDs, labels, dark/light flags, background & ink RGB), shared page transitions (`slide`/`fade`/`instant`), and platform font catalogs (13 native iOS families, 12 bundled OFL web families) | Web `web/tests/contracts.test.ts`; iOS `CoreModelsTests` |

## When to use a contract

Add or extend a contract when two or more platforms must agree on:
- User-facing terminology or formatting shared across clients.
- Shared palette tokens or layout geometry.
- Wire/URI/revision formats or deterministic classification/resolution algorithms.

Leave behavior platform-specific (no contract) when platforms intentionally diverge — for example, platform-specific margin step counts or saved-preference defaults tied to a single client's storage history.

## How each platform loads contracts

- **Web (`web/tests/contracts.test.ts`):** reads `../../docs/contracts/<name>.json` via `node:fs` + `fileURLToPath(new URL(..., import.meta.url))` in the `node` Vitest project (`pnpm --dir web exec vitest run --project node tests/contracts.test.ts`).
- **iOS (`clients/ios/Packages/TaiyakuKit/Tests/`):** locates `docs/contracts/<name>.json` by walking parents from `#filePath` and fails loudly via `#require` if missing (`swift test --package-path clients/ios/Packages/TaiyakuKit`).
- **Rust (`crates/`):** embeds the JSON at compile time with `include_str!(".../docs/contracts/<name>.json")` (`cargo test`).

## Changing a contract

1. Update the JSON vector(s) in `docs/contracts/<name>.json`.
2. Update every platform that enforces that contract in the same change (or explicitly coordinate follow-up PRs before changing an existing vector).
3. Run the enforcing test suites on every affected platform before merging.
