#!/usr/bin/env node
// Which of `ci.yml`'s jobs a pull request needs, from the paths it changes.
//
//   node scripts/ci-changes.mjs <base>          # a pull request's changes
//   node scripts/ci-changes.mjs --push <base>   # a push to `main`
//
// Prints `rust=`, `web=` and `site=`, each `true` or `false`, for the `changes` job
// to publish as outputs. `rust` covers `lint`, `test`, `default-features` and
// `wasm`. A path no rule names needs every job. See docs/ci.md, "What a pull
// request runs".

import { execFileSync } from 'node:child_process'
import { statedCounts } from './status-claims.mjs'

const STATUS_MD = 'docs/status.md'

// The first pattern that matches decides, so an exception sits above its tree.
const RULES = [
  { pattern: /^docs\/contracts\//, rust: true, web: true, site: false },
  { pattern: /^docs\//, rust: false, web: false, site: false },
  { pattern: /^[^/]+\.md$/, rust: false, web: false, site: false },
  // scripts/try-app-icons.test.mjs, which the `test` job runs, reads the icons and runs both scripts.
  { pattern: /^clients\/ios\/Resources\/AppIcon\//, rust: true, web: true, site: false },
  { pattern: /^clients\/ios\/scripts\//, rust: true, web: false, site: false },
  { pattern: /^clients\/ios\//, rust: false, web: false, site: false },
  { pattern: /^\.forgejo\/workflows\/ios\.yml$/, rust: false, web: false, site: false },
  // The `names-and-paths` workflow runs these scripts' tests itself, on every pull request.
  { pattern: /^\.forgejo\/workflows\/names-and-paths\.yml$/, rust: false, web: false, site: false },
  { pattern: /^scripts\/(check-names-and-paths|name-(entities|list|match))(\.test)?\.mjs$/, rust: false, web: false, site: false },
  // GitHub runs this workflow, not the forge, and the `changes` job tests its parts on every pull request.
  { pattern: /^\.github\/workflows\/release\.yml$/, rust: false, web: false, site: false },
  { pattern: /^scripts\/release-tags(\.test\.mjs|\.sh)$/, rust: false, web: false, site: false },
  // The comment guard reads the budget in the `changes` job, and `advisories.yml` reads `deny.toml`.
  { pattern: /^(scripts\/comment-budget\.json|deny\.toml|\.gitignore)$/, rust: false, web: false, site: false },
  { pattern: /^web\/public\/theme\.js$/, rust: true, web: true, site: false },
  // site/tests/app.rs holds the site's copies and colours to these.
  { pattern: /^web\/(src\/(styles\/(tokens|shell)\.css|Licence\.tsx|spdx\.ts)|public\/favicon\.svg)$/, rust: false, web: true, site: true },
  { pattern: /^site\//, rust: false, web: false, site: true },
  { pattern: /^web\//, rust: false, web: true, site: false },
  { pattern: /^crates\//, rust: true, web: false, site: false },
  // Cargo reads the root's config from `site/` too.
  { pattern: /^\.cargo\//, rust: true, web: false, site: true },
  { pattern: /^(Cargo\.(toml|lock)|rust-toolchain\.toml|\.config\/nextest\.toml)$/, rust: true, web: false, site: false },
  // Of the scripts, the `site` job runs `ci-volumes.sh` alone, and the picker decides whether it runs.
  { pattern: /^(Dockerfile|LICENSE|deploy\/|spike\/|scripts\/(?!ci-(changes|volumes)))/, rust: true, web: true, site: false },
]
const EVERYTHING = { rust: true, web: true, site: true }

// An empty diff is more likely a misread branch than a change that needs nothing.
export function jobsFor(paths, { testCountMoved = false } = {}) {
  if (paths.length === 0) return { ...EVERYTHING }
  const needs = paths.map((path) => RULES.find((rule) => rule.pattern.test(path)) ?? EVERYTHING)
  return {
    rust: testCountMoved || needs.some((need) => need.rust),
    web: needs.some((need) => need.web),
    site: needs.some((need) => need.site),
  }
}

// A change to the site often brings a change to the last two. The `docker` job leaves the same
// paths out when it decides on `:latest`: one that only this list had would leave it behind.
const NOT_THE_APP = /^(site\/|\.gitignore$|scripts\/comment-budget\.json$)/

// On `main` the app's jobs also lead to its image, which holds the commit it was built from, so a
// push runs all of them or, when it holds nothing of the app, none.
export function jobsForPush(paths) {
  const app = paths.length === 0 || paths.some((path) => !NOT_THE_APP.test(path))
  return { rust: app, web: app, site: jobsFor(paths).site }
}

const git = (...args) => execFileSync('git', args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 })

function main(args) {
  const push = args[0] === '--push'
  const base = args[push ? 1 : 0]
  if (!base) throw new Error('usage: ci-changes.mjs [--push] <base>')
  const mergeBase = git('merge-base', base, 'HEAD').trim()
  // `--no-renames` lists a moved file under its old path as well as its new one.
  const paths = git('diff', '--name-only', '--no-renames', '-z', mergeBase, 'HEAD').split('\0').filter(Boolean)
  const counts = (rev) => statedCounts(git('show', `${rev}:${STATUS_MD}`)).join()
  const testCountMoved = paths.includes(STATUS_MD) && counts(mergeBase) !== counts('HEAD')
  const jobs = push ? jobsForPush(paths) : jobsFor(paths, { testCountMoved })
  console.error(`${paths.length} changed path(s)${testCountMoved ? `, and a test count ${STATUS_MD} states moved` : ''}`)
  console.log(`rust=${jobs.rust}\nweb=${jobs.web}\nsite=${jobs.site}`)
}

if (import.meta.main) {
  try {
    main(process.argv.slice(2))
  } catch (err) {
    console.error(`ci-changes: ${err.message}`)
    process.exitCode = 2
  }
}
