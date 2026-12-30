// Tests for scripts/coverage-floor.mjs, run as `node --test` (node's own runner, no install).
//
// Each test gives the script a report it makes, in a tree it makes: the script reads the package's modules,
// the workspace's crates and `check-all.sh` from the directory it runs in, and a test that read the real ones
// would need a rule in scripts/ci-changes.mjs.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { after, test } from 'node:test'
import { fileURLToPath } from 'node:url'

const SCRIPT = fileURLToPath(new URL('coverage-floor.mjs', import.meta.url))
const PACKAGE = 'clients/ios/Packages/TaiyakuKit'
const MODULES = ['AppUI', 'CoreModels', 'DownloadEngine', 'Storage']

const root = mkdtempSync(join(tmpdir(), 'coverage-floor-test.'))
after(() => rmSync(root, { recursive: true, force: true }))

const put = (path, text) => {
  mkdirSync(dirname(join(root, path)), { recursive: true })
  writeFileSync(join(root, path), text)
}
for (const module of MODULES) put(`${PACKAGE}/Sources/${module}/One.swift`, '')
put('Cargo.toml', '[workspace]\nmembers = ["crates/*"]\n')
for (const crate of ['one', 'two']) put(`crates/${crate}/Cargo.toml`, '')
put('scripts/check-all.sh', 'cargo llvm-cov --fail-under-lines 91\n')

const file = (path, count, covered) => ({
  filename: `/work/taiyaku/${path}`,
  summary: { lines: { count, covered, percent: (covered / count) * 100 } },
})

/** 125 files of 800 lines spread over `modules`; 760 covered lines each are 95%, 752 are 94%. */
const kit = ({ modules = MODULES, covered = () => 760 } = {}) =>
  Array.from({ length: 125 }, (_, i) =>
    file(`${PACKAGE}/Sources/${modules[i % modules.length]}/File${i}.swift`, 800, covered(i)),
  )

/** 100 files of a dependency and 100 of the package's tests, none with a line covered. */
const others = () =>
  Array.from({ length: 100 }, (_, i) => [
    file(`${PACKAGE}/.build/checkouts/Zip/Sources/Zip/File${i}.swift`, 1000, 0),
    file(`${PACKAGE}/Tests/AppUITests/File${i}Tests.swift`, 1000, 0),
  ]).flat()

const run = (path) => {
  const { status, stdout, stderr } = spawnSync(process.execPath, [SCRIPT, path], { cwd: root, encoding: 'utf8' })
  return { status, output: stdout + stderr }
}
const check = (files) => {
  put('report.json', JSON.stringify({ data: [{ files }] }))
  return run('report.json')
}

test('a TaiyakuKit report above every floor passes, and dependencies and tests in it do not count', () => {
  const { status, output } = check([...others(), ...kit()])
  assert.equal(status, 0, output)
  assert.match(output, /125 files/)
  assert.match(output, /100000 lines, 95000 covered, 95\.00%/)
})

test('a total under the floor fails with both figures', () => {
  const { status, output } = check(kit({ covered: (i) => (i < 4 ? 751 : 752) }))
  assert.equal(status, 1, output)
  assert.match(output, /93\.99% < 94%/)
  assert.doesNotMatch(output, /94\.00%/)
})

test('a green run says the total, the lowest file and the number of files, each beside its floor, in two lines', () => {
  const { status, output } = check([
    ...kit({ covered: () => 780 }),
    file(`${PACKAGE}/Sources/Storage/Low.swift`, 2999, 2098),
    // A file with no line in it is in the report as 0%, and is no lowest file.
    { ...file(`${PACKAGE}/Sources/Storage/Empty.swift`, 1, 0), summary: { lines: { count: 0, covered: 0, percent: 0 } } },
    file(`${PACKAGE}/Sources/Storage/Whole.swift`, 200, 200),
  ])
  assert.equal(status, 0, output)
  const lines = output.trimEnd().split('\n')
  assert.equal(lines.length, 2, output)
  assert.match(lines[0], /128 files \(floor requires 121\)/)
  assert.match(lines[1], /103199 lines, 99798 covered, 96\.70% \(floor 94%\)/)
  // 69.957%, rounded down as in a failure.
  assert.match(lines[1], /lowest file TaiyakuKit\/Sources\/Storage\/Low\.swift at 69\.95% \(floor 65%\)$/)
})

test('a total at the floor passes', () => {
  const { status, output } = check(kit({ covered: () => 752 }))
  assert.equal(status, 0, output)
})

test('one file under its floor fails and is named', () => {
  const files = [...kit(), file(`${PACKAGE}/Sources/Storage/Dark.swift`, 100, 64)]
  const { status, output } = check(files)
  assert.equal(status, 1, output)
  assert.match(output, /TaiyakuKit\/Sources\/Storage\/Dark\.swift {2}lines 64\.00% < 65%/)
  assert.doesNotMatch(output, /< 94%/)
})

test('a figure just under a floor for one file is not shown as the floor, and one of two decimals is shown as it is', () => {
  const { status, output } = check([
    ...kit(),
    file(`${PACKAGE}/Sources/Storage/Near.swift`, 25000, 16249),
    // In floating point this is 50.029999999999994.
    file(`${PACKAGE}/Sources/Storage/Dark.swift`, 10000, 5003),
  ])
  assert.equal(status, 1, output)
  assert.match(output, /Near\.swift {2}lines 64\.99% < 65%/)
  assert.match(output, /Dark\.swift {2}lines 50\.03% < 65%/)
})

test('a report whose files have no lines fails', () => {
  const { status, output } = check(kit().map((entry) => ({ ...entry, summary: { lines: { count: 0, covered: 0, percent: 0 } } })))
  assert.equal(status, 1, output)
  assert.match(output, /no lines of TaiyakuKit/)
})

test('a module with no file in the report fails and is named', () => {
  const { status, output } = check(kit({ modules: MODULES.filter((module) => module !== 'DownloadEngine') }))
  assert.equal(status, 1, output)
  assert.match(output, /no file for 1 module\(s\): DownloadEngine\./)
})

test('a report with too few files of the package fails', () => {
  const { status, output } = check([...others(), ...kit().slice(0, 120)])
  assert.equal(status, 1, output)
  assert.match(output, /lists 120 file\(s\) for TaiyakuKit, fewer than the 121/)
})

test('a Swift report with only dependencies and tests fails', () => {
  const { status, output } = check(others())
  assert.equal(status, 2, output)
  assert.match(output, /no file under Packages\/TaiyakuKit\/Sources/)
})

test('a report that is missing or not JSON is an error', () => {
  put('broken.json', '{"data": [')
  for (const path of ['absent.json', 'broken.json']) {
    const { status, output } = run(path)
    assert.equal(status, 2, output)
    assert.match(output, new RegExp(`cannot read ${path}`))
  }
})

/** 80 files of 1,000 lines spread over `crates`, 95% covered. */
const workspace = (crates = ['one', 'two']) =>
  Array.from({ length: 80 }, (_, i) => file(`crates/${crates[i % crates.length]}/src/file${i}.rs`, 1000, 950))

test('a workspace crate with no file in the report fails and is named', () => {
  const { status, output } = check(workspace(['one']))
  assert.equal(status, 1, output)
  assert.match(output, /no file for 1 workspace crate\(s\): two\./)
})

test('a Rust report is still held to the Rust floors', () => {
  const crate = (covered) => [...workspace(), file('crates/one/src/low.rs', 100, covered)]
  const above = check(crate(60))
  assert.equal(above.status, 0, above.output)
  assert.match(above.output, /cargo llvm-cov json export/)
  assert.match(above.output, /under the 91% aggregate/)
  assert.doesNotMatch(above.output, /lowest file/)
  const below = check(crate(56))
  assert.equal(below.status, 1, below.output)
  assert.match(below.output, /crates\/one\/src\/low\.rs {2}lines 56\.00% < 57%/)
})
