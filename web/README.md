# web

A Vite + React + TypeScript app: a library grid over spec C1's browse API, and
a reader that swaps between two editions of the same manga volume, page by
page.

## Building and testing

From this directory:

```sh
pnpm install --frozen-lockfile
pnpm run build          # tsc -b && vite build
pnpm run build:renderer # tsc -b && node scripts/build-renderer.mjs
pnpm run typecheck      # tsc -b, no bundling — what CI runs
pnpm run test           # vitest run --project node: the node project alone
```

From the repository root, the same commands take `-C web` — which is the form
`scripts/check-all.sh` and the CI workflow use, since they run from there.

The tests are in `tests/`, which mirrors `src/`: `src/reads.ts` is tested in
`tests/reads.test.ts`, and the helpers only tests use are in `tests/support/`.
A file's suffix picks the vitest project that runs it (`vite.config.ts`), and
`tests/srcHoldsNoTests.test.ts` fails if a test file is left in `src/`, where
none of them would find it.

Include `.tsx` in component imports when a `.ts` helper has the same stem
ignoring case: use `./Viewport.tsx` for the component and `./viewport` for
the `viewport.ts` helper. Vite tries `.ts` before `.tsx`, so an extensionless
component import would load the helper on a case-insensitive filesystem.
Use the same component path in lazy imports and Vitest mocks.

`pnpm run dev` proxies `/api` and `/opds` to `taiyaku serve` (default
`http://127.0.0.1:8080`, override with `TAIYAKU_SERVE`) — see `vite.config.ts`.

`pnpm run preview` serves the production build in `dist/`, for a pass on a
device, and proxies `/api` and `/opds` as `pnpm run dev` does. Vite answers
only a request whose `Host` is localhost, a name under `.localhost`, or an IP
address, so `TAIYAKU_DEV_HOSTS`, which `dev` doesn't read, names any other
hosts `preview` should answer, comma-separated: the name the device reaches
this machine by, such as its tailnet name behind `tailscale serve`. Vite
matches each entry exactly, so give whole lowercase names without a port; an
entry with a leading dot matches the name and every subdomain.

```sh
TAIYAKU_DEV_HOSTS=example.test pnpm run preview
```

## Routes

`Routes.tsx`'s `AppRoutes`, over `react-router` — the first runtime dependency
beyond React since the project began, spec C1 §1:

| Route | Renders |
| ----- | ------- |
| `/` | the library grid — `Library.tsx`: a continue strip, three filter chips and an `added` sort, all client-side over `library.ts`'s `/api/library/*` client, under a search bar. `?library=N` narrows the page and its search to one library, and `?group=G` to the libraries of one of the account's groups together. The search bar is `SearchBar.tsx` over `searchHits.ts`: `?q=` in the URL, debounced through `debounce.ts` at the reader's own 250 ms, and while it holds a query its hits replace the grid and the chips, the sort and the continue strip go. Migration 8 tokenises both FTS5 indexes `trigram`, answering any query of three characters or more in either script; `browse::search`'s `LIKE` path answers the two `trigram` cannot. The grid and the hits are both `SeriesGrid.tsx` |
| `/series/:id` | one series and its volumes — `Series.tsx`: a grid or a table layout, an edition selector that dims a volume rather than removing it, and an optional `i` panel, which marks the volume read or unread and names a verdict and a paired count from `/api/library/works/{slug}` |
| `/search` | a redirect — `Search.tsx`: to `/` with its `q` and its `library` or `group`, so an old search link lands on the search bar with its hits |
| `/read/:work` | the comic reader (`App.tsx`) |
| `/book/:work` | the EPUB reader (`BookReader.tsx`) |

`ReaderSessionHost.tsx` keeps fullscreen across both readers' volume
handoffs. It mounts the adjacent work in a hidden slot, keeps the current
volume visible until the other is ready, then promotes the same mounted
reader and replaces the URL.

`Sidebar.tsx` draws the Libraries heading and, under it, the account's libraries in the order and groups of its arrangement (`arrangement.ts`), with the collapsed groups kept in this browser by `sidebarGroups.ts`; `Shell.tsx` puts the build's label (`VersionLabel.tsx`), More (`AccountMenu.tsx`) and the theme switch at its foot, in that order, wraps every screen but the reader and the `/search` redirect, and owns the one status fetch they need. The browse preferences are behind the View button on the Library view and on a series page (`ViewMenu.tsx`), generated from `browseModule.ts` exactly as `Settings.tsx` is generated from the reader's module registry. On a series page and on one library's page the same menu also has a row that is not generated, above Reset, which leaves it alone: `DirectionField.tsx`, the account's reading direction for that series or library, which `readingDirection.ts` reads from the server and saves there. Cover selection (`CoverSelect.tsx`, `useCoverSelection.ts`, `coverSelection.ts`) runs on Library (Continue, the grid and search hits) and on a series page's grid layout, entered from a cover's hover ring or the **Select** toggle beside View to mark selected works or series read or unread through `POST /api/library/marks`.

`/proposals`, `/config/*`, `/account`, `/about` and `/about/licence` are the proposals inbox, the configuration screens, the account screen, the about screen and the third-party licences (`Proposals.tsx`, `Config.tsx`, `Account.tsx`, `About.tsx`, `Licence.tsx`), each loaded from a lazy chunk (`routeChunks.ts`) in the shell and drawing a non-blank ground (`routeGrounds.tsx`) while its chunk loads. The inbox's Align tab lists each pair of volume files scored from 0.65 up to the automatic bar that is not in one volume yet and that an accept could join (`AlignSuggestions.tsx`, `AlignSuggestionRow.tsx`, `alignSuggestions.ts`); a row's **Make a rule…** hands its draft to the rule editor through `ruleAsk.ts`, and **Show larger pages** is `proposalPageSize.ts`'s. The account screen's Libraries section, which the reader's panel leaves out, is `LibraryArrangement.tsx`: its moves are `arrangementEdit.ts`'s, a drag's `arrangementDrag.ts`'s, and its saves `useArrangementSaves.ts`'s. Any other path redirects to `/`.

`pnpm run build:renderer` runs `scripts/build-renderer.mjs` to build the client (`dist/`) and its paired Node renderer (`dist-renderer/worker.mjs` and `pair.json`, protocol version 3) for the 11 SSR shell routes listed in `docs/contracts/document-routes.json`. Paired serving reads the `taiyaku_display` version 2 cookie written by `documentPreferences.ts` (including `layout` and `editionSelector` alongside the theme, locale, origin and browse preferences, and `collapsedGroups`, the sidebar's collapsed groups by account id, cut to 64 groups and to what fits in a 768-character value) so `/series/:id` and the other 10 SSR routes render their first paint in the browser's chosen layout; older v1 cookies and the 10 `clientOnly` routes fall back to the SPA.

**Every route sits under one sign-in gate**, `Gate.tsx`, which `main.tsx` wraps
around `AppRoutes`. It asks `/api/me` once per page load, draws nothing until
the answer arrives, and renders `Login.tsx` instead of the routes when the
answer is a 401 — spec C1 §5. Beside it, it asks `/api/demo`, whose answer says
whether a signed-out page offers a visit or the name and password form, and is
the form where that takes over a second more. The answer also names the privacy
policy the visit's page links to, where the server was given one. It is also the single registration of `api.ts`'s
`whenSignedOut`, which is a module-level slot, so a 401 arriving from *any*
later call — including the writes whose own `.catch` swallows the rejection —
lands on the same screen. Signing out unmounts everything below it rather than
resetting state by hand.

That gate is above the router rather than inside a screen, and the reason is a
regression it was written to close: sign-in lived inside `App` until 2026-08-21,
so once `/` became the library, a signed-out visitor reached a grid whose loads
401'd into an alert banner reading "not signed in", with no login screen
anywhere they could get to.

`gate.ts` holds the context and `useGate()`, split out from the component
because `useComponentExportOnlyModules` refuses a file that exports both.

## Signing in against a development server

Every route needs a credential since spec A2, so `serve` needs an account before
the reader can load anything:

```sh
taiyaku library user promote <name> --db /tmp/dev.db  # prompts twice
taiyaku serve some/taiyaku.json --addr 127.0.0.1:8080 --db /tmp/dev.db
pnpm run dev                                          # then sign in at :5173
```

**The proxy sets `changeOrigin: false`, and that is load-bearing rather than a
default nobody touched.** With it `true` the proxy rewrites `Host` to the target
while the browser's `Origin` stays `localhost:5173`, so the server's CSRF origin
check compares two different authorities and **every login answers 403**.
Measured on 2026-08-18; the fix is in the proxy rather than in the cookie policy,
because a production cookie must not be weakened for a development convenience.
See the notes, "Spec A2's measurements".

The session cookie carries no `Secure` here, correctly: nothing configures
`--trusted-proxy`, so it has to survive a plain-HTTP hop to `localhost`.

## Trying a branch on a server

`scripts/try-server.mjs` serves the branch of the worktree it is in, on a copy
of a library. Several can run at once, one for each branch, and none asks for a
password. The tab and the build's label carry the branch's name. From the
repository root:

```sh
export TAIYAKU_TRY_DB=/path/to/library.db   # or --db FILE on each run
scripts/try-server.mjs                      # the branch's name; stop it with Ctrl-C
scripts/try-server.mjs other-name           # another name, with a copy of its own
scripts/try-server.mjs --fresh              # a new copy of the library
scripts/try-server.mjs --login              # with the sign-in screen
scripts/try-server.mjs -- --log-requests requests.jsonl   # flags for `taiyaku serve`
```

It needs `web/node_modules`, and `wasm-pack` when the browser's WASM module has
to be built. It builds the server and the web app, then prints the address on
the tailnet, the address on this machine, the account, and the pid to stop it by.
It also stops on a `kill` of that pid, and takes its port off the tailnet either
way. With no working `tailscale` it says so and serves this machine only. A name
keeps its port, from 4500 to 4899, unless something else has it. Run the command
again after a change: nothing reloads by itself. The server gets none of the
shell's `TAIYAKU_*` variables, so such settings go after `--` as flags, except
`TAIYAKU_SSR`, which has no flag and cannot be set here.

- **The library must be one no server has open.** It is copied as a file, and a
  copy taken while a server writes to it can be broken.
- **The copy is kept between runs**, in `taiyaku-try/<name>` under
  `$XDG_CACHE_HOME` or `~/.cache`, so what was tried is still there. `--fresh`
  takes a new one. Use it too when an older branch cannot read the copy, or when
  the account's password was changed. Delete that directory once the branch is
  finished with: it holds a server binary, a library copy and a page cache.
- **The library's directories are the real ones.** In a new copy each is paused
  and none keeps documents, and no account may write `ComicInfo.xml` into
  archives. What is done in a try server can still change the real files, and the
  library that was copied does not know of it:
  - Correcting an alignment rewrites the work's `taiyaku.json`, if it has one.
  - A change to what a work holds, by an edit, a rule or a match, can rename the
    document it already has in `.taiyaku`.
  - Scan still reaches a paused directory, and the administrator can turn
    scanning, documents and writing `ComicInfo.xml` back on.
  - Adding a new directory puts a short-lived file in it and leaves it unpaused.
  - `--stump-url` with `--stump-key` after `--` makes the server write a
    `*.stump.json` beside a work's `taiyaku.json`, from the start on.

  To be safe from all of it, copy a library whose directories are on a read-only
  mount.
- **RAR and PDF files do not open**, because the server is a plain `cargo build`
  ([Building with RAR and PDF](../docs/guide/files.md#building-with-rar-and-pdf)).
- **Anyone on the tailnet is signed in**, as the library's first administrator.
  Signing out lasts until the next load. With `--login` that account's password
  is `pw`, and two servers open with `--login` sign each other out.
- **A load right after visiting another try server can skip the server-rendered
  page**, because the browser shares the `taiyaku_display` cookie between them.
  Try that page with one server open.
- **A branch from before this command** has neither it nor the name in the tab.
  Rebase it first.

## The WASM dependency

`taiyaku-wasm` is a `link:` dependency on `../crates/taiyaku-wasm/pkg`, which
is generated by `./scripts/build-wasm.sh` and gitignored. Unlike npm's `file:`,
which this project used before, `link:` tolerates `pkg/` not existing yet:
`pnpm install --frozen-lockfile` still succeeds against a fresh clone,
creating a dangling symlink rather than failing or copying stale content. See
`docs/ci.md`, "Running the compiled module in CI", for why `link:` replaced
`file:` and what the latter did instead.

This is also why CI does not need a Rust or wasm toolchain: `resolver.ts` is
the only file that imports `taiyaku-wasm` as a *value*, and no test loads the
binding. `resolver.test.ts` mocks `taiyaku-wasm` before it imports
`resolver.ts`, and the tests that would reach it through `App.tsx` mock
`resolver.ts` or `App.tsx` itself. `pnpm run typecheck` does still open
`resolver.ts` — other modules import its *types* — but its one `taiyaku-wasm`
import is marked `@ts-ignore` for exactly the case where `pkg/` doesn't exist
yet, so a missing package degrades the typecheck rather than failing it. See
`docs/ci.md` for how the install and `pnpm run typecheck` behave
against a clone where `pkg/` does not exist.
