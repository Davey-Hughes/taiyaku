// Tests for scripts/ci-changes.mjs, run as `node --test` (node's own runner, no install).
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, posix } from 'node:path'
import { after, beforeEach, describe, test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { jobsFor, jobsForPush } from './ci-changes.mjs'

const SCRIPT = fileURLToPath(new URL('./ci-changes.mjs', import.meta.url))
const ROOT = fileURLToPath(new URL('..', import.meta.url))

// A hook exports `GIT_DIR` and its kin, which would point these commands at the repository it runs in.
const ROOT_ENV = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('GIT_')))
// A scratch repository also ignores a person's own git config, which can set a hook. This checkout
// keeps it, since `safe.directory` may be what lets git read it.
const ENV = { ...ROOT_ENV, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' }

const NONE = { rust: false, web: false, site: false }
const RUST = { ...NONE, rust: true }
const WEB = { ...NONE, web: true }
const SITE = { ...NONE, site: true }
const RUST_AND_WEB = { ...RUST, web: true }
const WEB_AND_SITE = { ...WEB, site: true }
const ALL = { rust: true, web: true, site: true }

describe('the jobs a path needs', () => {
  for (const [path, want] of [
    ['clients/ios/App/AppMain.swift', NONE],
    ['clients/ios/README.md', NONE],
    ['clients/ios/Resources/AppIcon/shubun/light.svg', RUST_AND_WEB],
    ['clients/ios/scripts/render-app-icon.sh', RUST],
    ['clients/ios/scripts/inject-build-info.sh', RUST],
    ['.forgejo/workflows/ios.yml', NONE],
    ['.forgejo/workflows/names-and-paths.yml', NONE],
    ['scripts/check-names-and-paths.mjs', NONE],
    ['scripts/name-match.test.mjs', NONE],
    ['scripts/name-list.mjs', NONE],
    ['scripts/name-entities.mjs', NONE],
    ['.github/workflows/release.yml', NONE],
    ['.github/workflows/another.yml', ALL],
    ['scripts/release-tags.sh', NONE],
    ['scripts/release-tags.test.mjs', NONE],
    ['README.md', NONE],
    ['docs/guide/server.md', NONE],
    ['docs/status.md', NONE],
    ['docs/contracts/position-saves.json', RUST_AND_WEB],
    ['web/src/App.tsx', WEB],
    ['web/README.md', WEB],
    ['web/public/theme.js', RUST_AND_WEB],
    ['web/public/favicon.svg', WEB_AND_SITE],
    ['web/src/Licence.tsx', WEB_AND_SITE],
    ['web/src/styles/tokens.css', WEB_AND_SITE],
    ['web/src/styles/book.css', WEB],
    ['site/src/page.rs', SITE],
    ['site/Cargo.lock', SITE],
    ['site/README.md', SITE],
    ['crates/taiyaku-core/src/lib.rs', RUST],
    ['crates/taiyaku-wasm/README.md', RUST],
    ['Cargo.lock', RUST],
    ['rust-toolchain.toml', RUST],
    ['.config/nextest.toml', RUST],
    ['LICENSE', RUST_AND_WEB],
    ['.gitignore', NONE],
    ['deny.toml', NONE],
    ['scripts/comment-budget.json', NONE],
    ['Dockerfile', RUST_AND_WEB],
    ['scripts/ci-volumes.sh', ALL],
    ['scripts/ci-changes.mjs', ALL],
    ['.cargo/config.toml', { ...RUST, site: true }],
    ['.forgejo/workflows/ci.yml', ALL],
    ['scripts/check-all.sh', RUST_AND_WEB],
    ['a-new-tree/file.txt', ALL],
  ]) {
    test(path, () => assert.deepEqual(jobsFor([path]), want))
  }

  test('several paths need the jobs of each', () => {
    assert.deepEqual(jobsFor(['README.md', 'web/src/App.tsx', 'Cargo.toml']), RUST_AND_WEB)
    assert.deepEqual(jobsFor(['docs/status.md', 'clients/ios/project.yml']), NONE)
  })

  test('a moved test count needs the run that checks it', () => {
    assert.deepEqual(jobsFor(['docs/status.md'], { testCountMoved: true }), RUST)
  })

  test('an empty diff runs everything', () => assert.deepEqual(jobsFor([]), ALL))
})

describe('the jobs a push to main needs', () => {
  for (const [name, paths, want] of [
    ['only the site', ['site/src/page.rs', 'site/Cargo.lock'], SITE],
    ['a new picture of the site', ['site/assets/a.webp', '.gitignore', 'scripts/comment-budget.json'], SITE],
    ['only the app', ['crates/taiyaku-core/src/lib.rs'], RUST_AND_WEB],
    ['only docs, which the image of the commit still needs', ['docs/sidecar.md'], RUST_AND_WEB],
    ['the site and the app', ['site/src/page.rs', 'web/src/App.tsx'], ALL],
    ['an app file the site is held to', ['web/src/styles/tokens.css'], ALL],
    ['nothing', [], ALL],
  ]) {
    test(name, () => assert.deepEqual(jobsForPush(paths), want))
  }
})

// A job that reads a file its rule does not name would skip the pull request that breaks it.
describe('every file a job reads from outside its own tree runs that job', () => {
  const lines = (...args) => execFileSync('git', args, { cwd: ROOT, env: ROOT_ENV, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim().split('\n')
  const atRoot = new Set(lines('ls-tree', '--name-only', 'HEAD'))
  const kind = (path) => statSync(join(ROOT, path), { throwIfNoEntry: false })
  // A `../` path is read from its own file, or from the crate on a line naming `CARGO_MANIFEST_DIR`.
  // Where that names nothing, it counts when the rest starts with a name at the repository's root.
  const target = (from, read) => {
    const path = posix.join(from, read)
    if (!path.startsWith('../') && kind(path)) return path
    const rest = read.replace(/^(\.\.\/)+/, '')
    return atRoot.has(rest.split('/')[0]) ? rest : undefined
  }
  const reads = (tree) => {
    const options = ['-z', '-IF', '--no-color', '--no-line-number', '--no-column', '--no-heading', '--no-break']
    const found = lines('grep', ...options, '../', '--', tree, ':!*.md', ':!web/pnpm-lock.yaml').flatMap((hit) => {
      const [file, line] = hit.split('\0')
      const from = line.includes('CARGO_MANIFEST_DIR') ? file.split('/').slice(0, 2).join('/') : posix.dirname(file)
      return [...line.matchAll(/(\.\.\/)+[\w@.][\w@./-]*/g)].map(([read]) => target(from, read))
    })
    return [...new Set(found.filter(Boolean).map((path) => (kind(path)?.isDirectory() ? `${path.replace(/\/$/, '')}/` : path)))]
  }

  test('Rust', () => {
    const found = reads('crates')
    assert.ok(found.includes('web/public/theme.js'), 'the scan no longer finds a read known to be there')
    assert.deepEqual(found.filter((path) => !jobsFor([path]).rust), [])
  })

  test('web', () => {
    // The `web` job neither builds nor reads the generated wasm package.
    const found = reads('web').filter((path) => !path.startsWith('crates/taiyaku-wasm/pkg'))
    assert.ok(found.includes('clients/ios/Resources/AppIcon/shubun/light.svg'), 'the scan no longer finds a read known to be there')
    assert.deepEqual(found.filter((path) => !jobsFor([path]).web), [])
  })

  test('site', () => {
    const found = reads('site')
    assert.ok(found.includes('web/src/styles/tokens.css'), 'the scan no longer finds a read known to be there')
    assert.deepEqual(found.filter((path) => !jobsFor([path]).site), [])
  })
})

let repo
const git = (...args) =>
  execFileSync('git', ['-c', 'user.name=t', '-c', 'user.email=t@localhost', ...args], { cwd: repo, env: ENV, encoding: 'utf8' })
const put = (path, text) => {
  mkdirSync(dirname(join(repo, path)), { recursive: true })
  writeFileSync(join(repo, path), text)
}
const commit = () => {
  git('add', '-A')
  git('commit', '-q', '-m', 'change')
}
const status = (count, row) => `Six crates, ${count} tests\nTwenty-six of the ${count} are standing checks in\n${row}\n`

beforeEach(() => {
  if (repo) rmSync(repo, { recursive: true, force: true })
  repo = mkdtempSync(join(tmpdir(), 'ci-changes-'))
  git('init', '-q', '-b', 'main')
  put('docs/status.md', status('7,113', 'open'))
  put('web/src/a.ts', 'export const a = 1\n')
  commit()
  git('switch', '-q', '-c', 'branch')
})
after(() => rmSync(repo, { recursive: true, force: true }))

describe('the command', () => {
  const run = (base = 'main') => spawnSync('node', [SCRIPT, base], { cwd: repo, env: ENV, encoding: 'utf8' })

  test('prints a flag per group of jobs', () => {
    put('web/src/a.ts', 'export const a = 2\n')
    commit()
    assert.equal(run().stdout, 'rust=false\nweb=true\nsite=false\n')
  })

  test('a status row beside an unmoved count needs no Rust job', () => {
    put('docs/status.md', status('7,113', 'closed'))
    commit()
    assert.equal(run().stdout, 'rust=false\nweb=false\nsite=false\n')
  })

  test('a moved count needs the Rust jobs', () => {
    put('docs/status.md', status('7,114', 'open'))
    commit()
    assert.equal(run().stdout, 'rust=true\nweb=false\nsite=false\n')
  })

  test('a file moved out of a tree counts under both paths', () => {
    mkdirSync(join(repo, 'docs/guide'))
    renameSync(join(repo, 'web/src/a.ts'), join(repo, 'docs/guide/a.ts'))
    commit()
    assert.equal(run().stdout, 'rust=false\nweb=true\nsite=false\n')
  })

  test('what landed on the base since the branch left it does not count', () => {
    put('README.md', 'new\n')
    commit()
    git('switch', '-q', 'main')
    put('crates/x/src/lib.rs', '')
    commit()
    git('switch', '-q', 'branch')
    assert.equal(run().stdout, 'rust=false\nweb=false\nsite=false\n')
  })

  test('a base it cannot resolve fails and prints no flag', () => {
    for (const base of ['no-such-branch', '']) {
      const { status: code, stdout } = run(base)
      assert.notEqual(code, 0)
      assert.equal(stdout, '')
    }
  })
})

const jobs = Object.fromEntries(
  readFileSync(join(ROOT, '.forgejo/workflows/ci.yml'), 'utf8')
    .split(/^jobs:$/m)[1]
    .split(/^ {2}(?=[\w-]+:$)/m)
    .slice(1)
    .map((block) => [block.slice(0, block.indexOf(':')), block]),
)

// The forge passes a required check whose job was skipped, and a job whose `needs` failed is
// skipped by default, so without this condition a broken `changes` would skip the gate.
describe('ci.yml skips a job only on an explicit "false"', () => {
  const flags = { lint: 'rust', test: 'rust', 'default-features': 'rust', wasm: 'rust', web: 'web', site: 'site' }

  test('no job is left out of these tests', () => {
    assert.deepEqual(Object.keys(jobs), ['changes', ...Object.keys(flags), 'docker', 'site-image'])
  })

  // Neither image waits for the other's jobs, so a fault in the site cannot hold back the app's.
  test('each image waits for the jobs that check it', () => {
    const app = Object.keys(flags).filter((job) => job !== 'site')
    assert.ok(jobs.docker.includes(`\n    needs: [changes, ${app.join(', ')}]\n`))
    assert.ok(jobs['site-image'].includes('\n    needs: [changes, site]\n'))
    assert.ok(jobs.docker.includes("&& needs.changes.outputs.rust != 'false'\n"))
    assert.ok(jobs['site-image'].includes("&& needs.changes.outputs.site != 'false'\n"))
  })

  for (const [job, flag] of Object.entries(flags)) {
    test(job, () => {
      assert.match(jobs[job], /^ {4}needs: changes$/m)
      assert.ok(jobs[job].includes(`\n    if: always() && needs.changes.outputs.${flag} != 'false'\n`))
    })
  }
})

// The app and the site skip each other's builds, so a later commit to one must not keep
// `:latest` from the other's image, and a later commit to the same one must.
describe("which image moves its ':latest'", () => {
  const push = (job) => /- name: Push\n[^]*?run: \|\n((?: {10}.*\n)+)/.exec(jobs[job])[1]
  const moves = (job, later) => {
    git('switch', '-q', 'main')
    const sha = git('rev-parse', 'HEAD').trim()
    if (later) {
      put(later, 'later\n')
      commit()
    }
    const clone = join(repo, 'clone')
    git('clone', '-q', repo, clone)
    const bin = join(repo, 'bin')
    mkdirSync(bin)
    writeFileSync(join(bin, 'docker'), '#!/bin/sh\necho "$@"\n', { mode: 0o755 })
    const env = { ...ENV, PATH: `${bin}:${process.env.PATH}`, SHA: sha, SHORT: sha.slice(0, 7), EVENT: 'push' }
    const out = execFileSync('sh', ['-ec', push(job)], { cwd: clone, env, encoding: 'utf8' })
    assert.ok(out.includes(`:sha-${sha.slice(0, 7)}`))
    return / -t \S+:latest /.test(out)
  }
  for (const [job, later, want] of [
    ['docker', undefined, true],
    ['docker', 'site/src/page.rs', true],
    ['docker', '.gitignore', true],
    ['docker', 'scripts/comment-budget.json', true],
    ['docker', 'web/src/a.ts', false],
    ['site-image', undefined, true],
    ['site-image', 'web/src/a.ts', true],
    ['site-image', 'site/src/page.rs', false],
  ]) {
    test(`${job}, with ${later ?? 'nothing'} changed since`, () => assert.equal(moves(job, later), want))
  }
})

describe("the changes job's steps", () => {
  const step = (name) => new RegExp(`- name: ${name}\\n[^]*?run: \\|\\n((?: {10}.*\\n)+)`).exec(jobs.changes)[1]
  const pick = (baseRef, { path = 'web/src/a.ts', event = '', sha, before } = {}) => {
    put(path, 'export const a = 2\n')
    commit()
    const SHA = sha ?? git('rev-parse', 'HEAD').trim()
    symlinkSync(join(ROOT, 'scripts'), join(repo, 'scripts'))
    const output = join(repo, 'output')
    const env = { ...ENV, GITHUB_OUTPUT: output, BASE: 'main', FORGEJO_BASE_REF: baseRef, FORGEJO_EVENT_NAME: event, SHA, BEFORE: before ?? git('rev-parse', 'main').trim() }
    execFileSync('sh', ['-ec', step('Pick the jobs')], { cwd: repo, env, encoding: 'utf8' })
    return readFileSync(output, 'utf8')
  }

  test('a pull request into main gets the jobs it needs', () => assert.equal(pick('main'), 'rust=false\nweb=true\nsite=false\n'))
  // A retarget starts no run of ci.yml, so a skip earned against another branch would pass on `main`.
  test('a pull request into another branch gets every job', () => assert.equal(pick('feature'), 'rust=true\nweb=true\nsite=true\n'))
  test('a push of the site alone gets its job alone', () =>
    assert.equal(pick('', { path: 'site/src/page.rs', event: 'push' }), 'rust=false\nweb=false\nsite=true\n'))
  test('a push of the app alone leaves the site out', () =>
    assert.equal(pick('', { event: 'push' }), 'rust=true\nweb=true\nsite=false\n'))
  // The clone is main's tip, so a second merge can be what is on disk.
  test('a push whose clone is a later commit gets every job', () =>
    assert.equal(pick('', { path: 'site/src/page.rs', event: 'push', sha: '0'.repeat(40) }), 'rust=true\nweb=true\nsite=true\n'))
  test('a push of several commits gets every job', () =>
    assert.equal(pick('', { path: 'site/src/page.rs', event: 'push', before: '0'.repeat(40) }), 'rust=true\nweb=true\nsite=true\n'))
  test('a refresh gets every job', () => {
    assert.equal(pick('', { path: 'site/src/page.rs', event: 'schedule' }), 'rust=true\nweb=true\nsite=true\n')
  })

  const findBase = (headSha) => {
    git('update-ref', 'refs/pull/1/head', 'HEAD')
    const clone = join(repo, 'clone')
    git('clone', '-q', repo, clone)
    const output = join(repo, 'output')
    writeFileSync(output, '')
    const env = { ...ENV, GITHUB_OUTPUT: output, FORGEJO_BASE_REF: 'main', FORGEJO_REF: 'refs/pull/1/head', HEAD_SHA: headSha }
    const result = spawnSync('sh', ['-ec', step('Find the base')], { cwd: clone, env, encoding: 'utf8' })
    return { ...result, output: readFileSync(output, 'utf8') }
  }

  // The skips would be posted on the commit the run began from, which another pull request may share.
  test('a re-run whose pull request has moved on fails', () => {
    const { status: code, stderr } = findBase('0'.repeat(40))
    assert.equal(code, 1)
    assert.match(stderr, /has moved to/)
  })
  test('a run on the commit it reports on finds the base', () => {
    assert.ok(jobs.changes.includes('\n          HEAD_SHA: ${{ github.event.pull_request.head.sha }}\n'))
    const { status: code, stderr, output } = findBase(git('rev-parse', 'HEAD').trim())
    assert.equal(code, 0, stderr)
    assert.equal(output, 'rev=refs/remotes/origin/main\n')
  })

  test('every step another one reads has that id', () => {
    const read = [...jobs.changes.matchAll(/steps\.([\w-]+)\.outputs/g)].map((match) => match[1])
    assert.deepEqual([...new Set(read)].sort(), ['base', 'pick'])
    for (const id of read) assert.match(jobs.changes, new RegExp(`^ {8}id: ${id}$`, 'm'))
  })

  test('each flag is published under its own name', () => {
    for (const flag of ['rust', 'web', 'site']) assert.ok(jobs.changes.includes(`\n      ${flag}: \${{ steps.pick.outputs.${flag} }}\n`))
  })
})
