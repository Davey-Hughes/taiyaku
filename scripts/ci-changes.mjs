#!/usr/bin/env node
// Which of `ci.yml`'s jobs a pull request needs, from the paths it changes.
//
//   node scripts/ci-changes.mjs <base>
//
// Prints `rust=` and `web=`, each `true` or `false`, for the `changes` job to
// publish as outputs. `rust` covers `lint`, `test`, `default-features` and
// `wasm`. A path no rule names needs every job. See docs/ci.md, "What a pull
// request runs".

import { execFileSync } from 'node:child_process'
import { statedCounts } from './status-claims.mjs'

const STATUS_MD = 'docs/status.md'

// The first pattern that matches decides, so an exception sits above its tree.
const RULES = [
  { pattern: /^docs\/contracts\//, rust: true, web: true },
  { pattern: /^docs\//, rust: false, web: false },
  { pattern: /^[^/]+\.md$/, rust: false, web: false },
  // scripts/try-app-icons.test.mjs, which the `test` job runs, reads the icons and runs both scripts.
  { pattern: /^clients\/ios\/Resources\/AppIcon\//, rust: true, web: true },
  { pattern: /^clients\/ios\/scripts\//, rust: true, web: false },
  { pattern: /^clients\/ios\//, rust: false, web: false },
  { pattern: /^\.forgejo\/workflows\/ios\.yml$/, rust: false, web: false },
  // The `names-and-paths` workflow runs these scripts' tests itself, on every pull request.
  { pattern: /^\.forgejo\/workflows\/names-and-paths\.yml$/, rust: false, web: false },
  { pattern: /^scripts\/(check-names-and-paths|name-(entities|list|match))(\.test)?\.mjs$/, rust: false, web: false },
  // GitHub runs this workflow, not the forge, and the `changes` job tests its parts on every pull request.
  { pattern: /^\.github\/workflows\/release\.yml$/, rust: false, web: false },
  { pattern: /^scripts\/release-tags(\.test\.mjs|\.sh)$/, rust: false, web: false },
  { pattern: /^web\/public\/theme\.js$/, rust: true, web: true },
  { pattern: /^web\//, rust: false, web: true },
  { pattern: /^(crates|\.cargo)\//, rust: true, web: false },
  { pattern: /^(Cargo\.(toml|lock)|rust-toolchain\.toml|\.config\/nextest\.toml)$/, rust: true, web: false },
]
const EVERYTHING = { rust: true, web: true }

// An empty diff is more likely a misread branch than a change that needs nothing.
export function jobsFor(paths, { testCountMoved = false } = {}) {
  if (paths.length === 0) return { ...EVERYTHING }
  const needs = paths.map((path) => RULES.find((rule) => rule.pattern.test(path)) ?? EVERYTHING)
  return { rust: testCountMoved || needs.some((need) => need.rust), web: needs.some((need) => need.web) }
}

const git = (...args) => execFileSync('git', args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 })

function main(base) {
  if (!base) throw new Error('usage: ci-changes.mjs <base>')
  const mergeBase = git('merge-base', base, 'HEAD').trim()
  // `--no-renames` lists a moved file under its old path as well as its new one.
  const paths = git('diff', '--name-only', '--no-renames', '-z', mergeBase, 'HEAD').split('\0').filter(Boolean)
  const counts = (rev) => statedCounts(git('show', `${rev}:${STATUS_MD}`)).join()
  const testCountMoved = paths.includes(STATUS_MD) && counts(mergeBase) !== counts('HEAD')
  const jobs = jobsFor(paths, { testCountMoved })
  console.error(`${paths.length} changed path(s)${testCountMoved ? `, and a test count ${STATUS_MD} states moved` : ''}`)
  console.log(`rust=${jobs.rust}\nweb=${jobs.web}`)
}

if (import.meta.main) {
  try {
    main(process.argv[2])
  } catch (err) {
    console.error(`ci-changes: ${err.message}`)
    process.exitCode = 2
  }
}
