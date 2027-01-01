import { fileURLToPath } from 'node:url'
import { playwright } from '@vitest/browser-playwright'
// `vitest/config`'s `defineConfig`, not `vite`'s: the `test` key below is
// Vitest's extension to the Vite config, and `vite`'s own type does not know
// it — `tsc -b` typechecks this file, so the wrong import is a build failure
// rather than a silently ignored block.
import { defaultExclude, defineConfig } from 'vitest/config'
import react from '@vitejs/plugin-react'
import { servedImages } from './browserCommands.ts'
import { favicons } from './favicons.ts'
import { stripWoff } from './src/stripWoff.ts'
import { vitestReconnect } from './vitestReconnect.ts'

// taiyaku-wasm is a `link:` dependency, linked into node_modules from
// crates/taiyaku-wasm/pkg — a directory outside `web/`. Vite's dev-server
// filesystem allowlist otherwise refuses to serve the wasm asset from there,
// so the allowlist is widened to exactly that package directory rather than
// disabled. Resolved relative to this file, not hard-coded, since the repo is
// checked out at different paths on different machines.
const wasmPkgDir = fileURLToPath(new URL('../crates/taiyaku-wasm/pkg', import.meta.url))

// The repository's own licence, which `src/licenceTexts.ts` bundles for the
// licence page with `?raw`, is outside `web/` too, and is allowed as the one
// file so the allowlist reaches nothing else at the repository's root. **It
// is named twice, with and without the query**: Vite's check on a `?raw` id
// passes only when both the file and the id with its query are allowed, and
// an entry matches only its exact spelling, where a directory's matches
// everything beneath it, query and all. Without the second name the `jsdom`
// project refuses the import ("Denied ID").
const licenceFile = fileURLToPath(new URL('../LICENSE', import.meta.url))
const licenceAllow = [licenceFile, `${licenceFile}?raw`]

// Headless Chromium on Linux rounds every glyph's width to a whole pixel.
// macOS, phones and any screen of a higher density draw them at their real
// widths, so a box sized to fit its words here could wrap there. With this
// flag Linux draws the widths macOS does.
const REAL_TEXT_WIDTHS = ['--font-render-hinting=none']

// The browser tests that need a scrollbar to take its width: see the
// `browser` project's `instances`.
const SHOWN_SCROLLBARS = 'tests/**/*.scrollbars.browser.test.tsx'

// The two-page tests, run in WebKit and Firefox as well as Chromium (spec
// 2026-11-28 §8). WebKit is the iPad's engine, and leaves a multicol box's
// end padding out of what it scrolls, which only a run there sees at a
// book's end. Firefox is the owner's desktop browser (O135), and has neither
// of the settings WebKit and Chromium lay a vertical spread out by (spec
// §6.3), so the run there checks that a vertical book keeps one page
// (O644). Only Chromium has CDP, so these files never import
// `tests/support/touch.ts`, whose taps drive it.
const TWO_PAGES = 'tests/**/*.spread.browser.test.tsx'

// The paged book's lazily fetched figures (O332), run in WebKit and Firefox
// as well as Chromium: each engine's own `loading="lazy"` decides when a
// figure off the page is asked for, so whether a page turned or jumped to
// finds it asked for. The file holds a figure's bytes back through
// `browserCommands.ts`'s Playwright routing, not CDP, which only Chromium has.
const LAZY_FIGURES = 'tests/bookLazyFigures.browser.test.tsx'

// The paged book's flows (O831), run in WebKit and Firefox as well as
// Chromium: a book is cut into flows because WebKit stops painting a
// multicolumn box past a length a long book reaches, and each engine lays a
// flow's columns, and the end margin `sizeFlows` gives it, out by its own
// code, so only a run in each sees whether the next flow starts on a page of
// its own. Each also names a spinner's step (the labeller's page field) and
// moves focus off a disabled button (the Align tab's open row) in its own way.
// Only Chromium has CDP, so none of these imports `tests/support/touch.ts`.
const IN_EVERY_ENGINE = 'tests/**/*.engines.browser.test.tsx'

// The reader is served from Vite in development and talks to `taiyaku serve`
// on another port. Proxying rather than enabling CORS on the server: CORS
// would be a production-facing change made for a development convenience, and
// `serve` has no browser-specific assumptions today — a constraint the design
// keeps deliberately, so a native shell can use the same API.
export default defineConfig(({ isSsrBuild }) => ({
  plugins: isSsrBuild ? [react()] : [react(), favicons()],
  // `@fontsource`'s `.woff` fallbacks, removed before Vite emits them: every
  // browser that can draw the tokens loads the `.woff2` beside each one. See
  // `src/stripWoff.ts`.
  css: { postcss: { plugins: [stripWoff()] } },
  // **Three test projects, because three different questions need three
  // different environments.**
  //
  // `node` is pure TypeScript with no DOM, which is why `decode.ts` and
  // friends were written to be importable without one. Fast.
  //
  // `jsdom` is for components: a DOM without a layout engine, cheap enough
  // for CI to run on every push. See that project's own comment below for why
  // it is not simply folded into `browser`.
  //
  // `browser` exists for what neither of the other two can answer at all:
  // visual defects such as cell widths flapping under still artwork, a pair
  // tearing, or a page drawn at the wrong size. `jsdom` has no layout engine,
  // so `getBoundingClientRect` there returns zeroes and none of it is
  // observable. It also has no real `HTMLImageElement.decode()`, which is the
  // seam the whole page-turn mechanism is built on. A real browser has both.
  //
  // Kept deliberately small: browser tests are slow and need a downloaded
  // Chromium, so they cover the properties nothing else can see rather than
  // duplicating what the other two projects already pin.
  test: {
    projects: [
      {
        extends: true,
        test: {
          name: 'node',
          include: ['tests/**/*.test.ts'],
          exclude: ['tests/**/*.browser.test.*'],
          // Vitest's default `css: false` stubs every CSS import — `?raw`
          // included — to an empty string. The tests that read stylesheet
          // text rather than render it (jsdom resolves neither `light-dark()`
          // nor a composited `opacity`) need the real text, so CSS is
          // processed for every `.css` file under `src/` and nothing else —
          // not `css: true`. **Every** file there, not a list of the ones
          // read today: a stylesheet left off the list reaches
          // `colourLiterals.test.ts` as `''` and is counted as holding no
          // colour at all, which is why that test also refuses an empty
          // one.
          css: { include: [/\/src\/.+\.css(?:\?|$)/] },
        },
      },
      {
        extends: true,
        test: {
          // **Components, in jsdom rather than in the browser project.** The
          // browser project needs a downloaded Chromium that CI deliberately
          // does not carry, so anything measured there is invisible to the
          // gate and a developer's local number would exceed CI's. A gate has
          // to measure what CI can reproduce. What jsdom structurally cannot
          // see — real layout, real HTMLImageElement.decode() — stays in the
          // browser project, which is why both exist.
          name: 'jsdom',
          environment: 'jsdom',
          // The same flag the `browser` project sets. Without it React says
          // nothing about a state update made outside `act`, so a test making
          // one passes in silence — see `browser-setup.ts`'s own doc. The
          // second gives jsdom's `localStorage` in place of Node's, which reads
          // `undefined` here.
          setupFiles: [
            './tests/support/browser-setup.ts',
            './tests/support/jsdom-storage.ts',
          ],
          include: ['tests/**/*.test.tsx'],
          exclude: ['tests/**/*.browser.test.tsx'],
        },
      },
      {
        extends: true,
        plugins: [vitestReconnect()],
        test: {
          name: 'browser',
          include: ['tests/**/*.browser.test.tsx'],
          setupFiles: ['./tests/support/browser-setup.ts'],
          browser: {
            enabled: true,
            // A factory, not a string: Vitest refuses the string form of
            // `browser.provider` outright.
            provider: playwright(),
            headless: true,
            // `browserCommands.ts`: images a test serves, and holds back, in
            // every engine below.
            commands: servedImages,
            // **Two launches of one Chromium, then WebKit and Firefox**, all
            // run by `--project browser`, so by `test:browser` and
            // `scripts/check-all.sh`. Playwright starts headless Chromium with
            // `--hide-scrollbars`, so a scrollbar there takes no width, and a
            // layout that a scrollbar's width decides cannot be seen: the
            // files matching `SHOWN_SCROLLBARS` run only in the second
            // launch, which leaves that flag out, and every other file in the
            // first.
            instances: [
              {
                browser: 'chromium',
                provider: playwright({ launchOptions: { args: REAL_TEXT_WIDTHS } }),
                // An instance's `exclude` replaces the project's rather than
                // adding to it, so Vitest's own defaults are named again.
                exclude: [...defaultExclude, SHOWN_SCROLLBARS],
              },
              {
                browser: 'chromium',
                name: 'browser (chromium, scrollbars shown)',
                include: [SHOWN_SCROLLBARS],
                provider: playwright({
                  launchOptions: {
                    args: REAL_TEXT_WIDTHS,
                    ignoreDefaultArgs: ['--hide-scrollbars'],
                  },
                }),
              },
              // The two-page, lazy-figure and flow files alone run in WebKit
              // and Firefox too, for the reasons `TWO_PAGES`'s,
              // `LAZY_FIGURES`'s and `IN_EVERY_ENGINE`'s comments give.
              {
                browser: 'webkit',
                name: 'browser (webkit)',
                include: [TWO_PAGES, LAZY_FIGURES, IN_EVERY_ENGINE],
              },
              {
                browser: 'firefox',
                name: 'browser (firefox)',
                include: [TWO_PAGES, LAZY_FIGURES, IN_EVERY_ENGINE],
                // Vitest 5.1 turns Firefox's multiple import maps on, then
                // adds an import map after a modulepreloaded module has
                // linked: that trips an assertion in Playwright 1.62.1's
                // Firefox, and the page crashes. Off, Vitest finds late import
                // maps unsupported and mocks by request interception (O874).
                // An instance's provider replaces the project's whole, so a
                // project provider option has to be set here too.
                provider: playwright({
                  launchOptions: {
                    firefoxUserPrefs: {
                      'dom.multiple_import_maps.enabled': false,
                      // Firefox's own smooth scroll follows the system's
                      // Reduce Motion, which Playwright's `reducedMotion`
                      // leaves as it is, and a slide turn needs it to move.
                      'ui.prefersReducedMotion': 0,
                    },
                  },
                }),
              },
            ],
          },
        },
      },
    ],
    // **`include` is set explicitly and that is the whole point.** v8 coverage
    // instruments what the run loaded, so a file no test imports is absent
    // from the report rather than sitting at 0%. A gate built on the default
    // would enforce nothing while reading beautifully.
    //
    // Exclusions are named individually with a reason, never a wildcard: a
    // wildcard silently swallows the next file that matches it, which is the
    // exact failure this gate exists to prevent.
    coverage: {
      provider: 'v8',
      include: ['src/**/*.ts', 'src/**/*.tsx'],
      exclude: [
        'src/**/*.d.ts',
        // Entry point: it calls createRoot. Nothing to assert.
        'src/main.tsx',
        // The labeller's own entry point — the same shape as `main.tsx`
        // above, for the same reason: a handful of lines binding `Labeller`
        // to the real ports and calling `createRoot`, nothing to assert.
        'src/label.tsx',
        // Exercised as a standalone Node process by renderWorker.test.ts.
        'src/renderWorker.ts',
        // Runs inside a Web Worker, which neither the node nor the jsdom
        // project can start; `load.browser.test.tsx` drives it.
        'src/pageMatch/worker.ts',
        // Loads images and starts the worker, which only a browser does; the
        // same test drives it.
        'src/pageMatch/load.ts',
      ],
      reporter: ['text', 'json-summary'],
      // **Set at the end, at what was achieved, minus two points.** Not chosen
      // up front: a threshold picked before the work is either unreachable or
      // vacuous. The measured figure sits beside each one so a later reader can
      // see the headroom without re-running anything, and the margin is small
      // enough that losing one covered suite still trips it. See `docs/ci.md`,
      // "The coverage gates".
      //
      // Two points, rather than one or five: v8 counts what the run loaded, so
      // an unrelated change to which files a test imports moves these by
      // fractions. Five would let a whole module regress in silence.
      //
      // Read these from `coverage/coverage-summary.json`, not from the text
      // table, which omits every file at 100% on all four metrics.
      //
      // **The margins narrow on their own.** Files added later can measure
      // below the tree's own rate and dilute it, taking a margin down without a
      // single gate run going red (O103). **The number to move when this fires
      // is the coverage, not the bar.** `docs/ci.md` has the arithmetic.
      thresholds: {
        statements: 96, // measured 97.72, was 98.03 when set
        branches: 92, // measured 94.05, was 94.38 when set
        functions: 97, // measured 99.16, was 99.29 when set
        lines: 97, // measured 99.31, was 99.53 when set
        // **These are aggregate, and an aggregate cannot see one module go
        // dark.** Skipping the whole of `pairing.test.ts` drops `pairing.ts`
        // well below 100% and the total hardly at all, because `App.test.tsx`
        // exercises it transitively through a mounted reader. Both thresholds
        // still pass. `scripts/coverage-floor.mjs` is the other half of this
        // gate and catches exactly that; vitest cannot express both here — a
        // glob entry is aggregated over its matches, and `perFile` inside one
        // is ignored.
      },
    },
  },
  build: {
    // **The stylesheet is built for the browsers the UI supports, so
    // `light-dark()` ships as written (O218).** Left alone, `cssTarget`
    // follows `build.target`, whose default in Vite 8 is Chrome and Edge 111,
    // Firefox 114 and Safari 16.4 — all older than `light-dark()`. For those
    // Lightning CSS compiles each paired token to
    // `var(--lightningcss-light, <paper>) var(--lightningcss-dark, <ink>)`,
    // and a `var()` is substituted where the token is declared, on `:root`.
    // `.reader` then inherits tokens already resolved for the page's theme,
    // whatever its own `color-scheme` says, and a reader in a light theme
    // would draw its bars from the Paper half.
    //
    // These five are the first versions Lightning CSS leaves the function
    // alone for. The UI needs them already, since the themed colour tokens are
    // `light-dark()` pairs: spec 2026-09-17 §3 gives the Safari figure.
    // `build.target`, which the scripts are built for, is not set.
    // `tests/builtStylesheet.test.ts` builds the stylesheet and holds it.
    cssTarget: ['chrome123', 'edge123', 'firefox120', 'safari17.5', 'ios17.5'],
    rolldownOptions: isSsrBuild ? undefined : {
      // Two entries. Without this Vite takes index.html alone and the
      // labeller silently does not ship -- there is no error, just a missing
      // page.
      input: {
        main: fileURLToPath(new URL('index.html', import.meta.url)),
        label: fileURLToPath(new URL('label.html', import.meta.url)),
      },
    },
  },
  // **Device passes only.** `vite preview` serves the production build, and
  // `allowedHosts` is what lets it answer a request whose `Host` is this
  // machine's tailnet name rather than localhost — which is how an iPhone
  // reaches it, and iOS wants TLS, which `tailscale serve` terminates in
  // front of this. `TAIYAKU_DEV_HOSTS` lists the names (`web/README.md`), each
  // exact rather than `true`: the check exists to stop DNS rebinding, and a
  // named host keeps that protection everywhere else. Nothing in production
  // uses `vite preview`.
  preview: {
    allowedHosts: (process.env.TAIYAKU_DEV_HOSTS ?? '')
      .split(',')
      .map((host) => host.trim())
      .filter((host) => host !== ''),
  },
  server: {
    fs: {
      allow: ['.', wasmPkgDir, ...licenceAllow],
    },
    // **`changeOrigin: false` is a decision, not a default left alone.** With
    // it `true`, the proxy rewrites `Host` to the target while the browser's
    // `Origin` stays `localhost:5173` — so spec A2's origin check compares
    // `localhost:5173` against `127.0.0.1:8080`, and every login through
    // `pnpm dev` would answer **403**. The fix is in the dev proxy and not in
    // the cookie policy: a production cookie must not be weakened for a
    // development convenience.
    //
    // So the proxy forwards the `Host` the browser sent, which is the one its
    // `Origin` names. Nothing here needs the rewrite: the target is this
    // project's own `serve`, which routes on the path and reads `Host` only to
    // compare it against `Origin`.
    proxy: {
      '/api': { target: process.env.TAIYAKU_SERVE ?? 'http://127.0.0.1:8080', changeOrigin: false },
      '/opds': { target: process.env.TAIYAKU_SERVE ?? 'http://127.0.0.1:8080', changeOrigin: false },
    },
  },
}))
