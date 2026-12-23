// Tests for scripts/ci-changes.mjs, run as `node --test` (node's own runner, no install).
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, posix } from 'node:path'
import { after, beforeEach, describe, test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { jobsFor } from './ci-changes.mjs'

const SCRIPT = fileURLToPath(new URL('./ci-changes.mjs', import.meta.url))
const ROOT = fileURLToPath(new URL('..', import.meta.url))

// A hook exports `GIT_DIR` and its kin, which would point these commands at the repository it runs in.
const ROOT_ENV = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('GIT_')))
// A scratch repository also ignores a person's own git config, which can set a hook. This checkout
// keeps it, since `safe.directory` may be what lets git read it.
const ENV = { ...ROOT_ENV, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' }

const NONE = { rust: false, web: false }
const RUST = { rust: true, web: false }
const WEB = { rust: false, web: true }
const ALL = { rust: true, web: true }

describe('the jobs a path needs', () => {
  for (const [path, want] of [
    ['clients/ios/App/AppMain.swift', NONE],
    ['clients/ios/README.md', NONE],
    ['clients/ios/Resources/AppIcon/shubun/light.svg', ALL],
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
    ['docs/contracts/position-saves.json', ALL],
    ['web/src/App.tsx', WEB],
    ['web/README.md', WEB],
    ['web/public/theme.js', ALL],
    ['crates/taiyaku-core/src/lib.rs', RUST],
    ['crates/taiyaku-wasm/README.md', RUST],
    ['Cargo.lock', RUST],
    ['rust-toolchain.toml', RUST],
    ['.config/nextest.toml', RUST],
    ['LICENSE', ALL],
    ['.forgejo/workflows/ci.yml', ALL],
    ['scripts/check-all.sh', ALL],
    ['a-new-tree/file.txt', ALL],
  ]) {
    test(path, () => assert.deepEqual(jobsFor([path]), want))
  }

  test('several paths need the jobs of each', () => {
    assert.deepEqual(jobsFor(['README.md', 'web/src/App.tsx', 'Cargo.toml']), ALL)
    assert.deepEqual(jobsFor(['docs/status.md', 'clients/ios/project.yml']), NONE)
  })

  test('a moved test count needs the run that checks it', () => {
    assert.deepEqual(jobsFor(['docs/status.md'], { testCountMoved: true }), RUST)
  })

  test('an empty diff runs everything', () => assert.deepEqual(jobsFor([]), ALL))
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
    assert.equal(run().stdout, 'rust=false\nweb=true\n')
  })

  test('a status row beside an unmoved count needs no Rust job', () => {
    put('docs/status.md', status('7,113', 'closed'))
    commit()
    assert.equal(run().stdout, 'rust=false\nweb=false\n')
  })

  test('a moved count needs the Rust jobs', () => {
    put('docs/status.md', status('7,114', 'open'))
    commit()
    assert.equal(run().stdout, 'rust=true\nweb=false\n')
  })

  test('a file moved out of a tree counts under both paths', () => {
    mkdirSync(join(repo, 'docs/guide'))
    renameSync(join(repo, 'web/src/a.ts'), join(repo, 'docs/guide/a.ts'))
    commit()
    assert.equal(run().stdout, 'rust=false\nweb=true\n')
  })

  test('what landed on the base since the branch left it does not count', () => {
    put('README.md', 'new\n')
    commit()
    git('switch', '-q', 'main')
    put('crates/x/src/lib.rs', '')
    commit()
    git('switch', '-q', 'branch')
    assert.equal(run().stdout, 'rust=false\nweb=false\n')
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
  const flags = { lint: 'rust', test: 'rust', 'default-features': 'rust', wasm: 'rust', web: 'web' }

  test('no job is left out of these tests', () => {
    assert.deepEqual(Object.keys(jobs), ['changes', ...Object.keys(flags), 'docker'])
  })

  test('docker waits for every other job', () => {
    assert.ok(jobs.docker.includes(`\n    needs: [changes, ${Object.keys(flags).join(', ')}]\n`))
  })

  for (const [job, flag] of Object.entries(flags)) {
    test(job, () => {
      assert.match(jobs[job], /^ {4}needs: changes$/m)
      assert.ok(jobs[job].includes(`\n    if: always() && needs.changes.outputs.${flag} != 'false'\n`))
    })
  }
})

describe("the changes job's steps", () => {
  const step = (name) => new RegExp(`- name: ${name}\\n[^]*?run: \\|\\n((?: {10}.*\\n)+)`).exec(jobs.changes)[1]
  const pick = (baseRef) => {
    put('web/src/a.ts', 'export const a = 2\n')
    commit()
    symlinkSync(join(ROOT, 'scripts'), join(repo, 'scripts'))
    const output = join(repo, 'output')
    const env = { ...ENV, GITHUB_OUTPUT: output, BASE: 'main', FORGEJO_BASE_REF: baseRef }
    execFileSync('sh', ['-ec', step('Pick the jobs')], { cwd: repo, env, encoding: 'utf8' })
    return readFileSync(output, 'utf8')
  }

  test('a pull request into main gets the jobs it needs', () => assert.equal(pick('main'), 'rust=false\nweb=true\n'))
  // A retarget starts no run of ci.yml, so a skip earned against another branch would pass on `main`.
  test('a pull request into another branch gets every job', () => assert.equal(pick('feature'), 'rust=true\nweb=true\n'))
  test('a push gets every job', () => assert.equal(pick(''), 'rust=true\nweb=true\n'))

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
    for (const flag of ['rust', 'web']) assert.ok(jobs.changes.includes(`\n      ${flag}: \${{ steps.pick.outputs.${flag} }}\n`))
  })
})
