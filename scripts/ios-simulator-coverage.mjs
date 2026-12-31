#!/usr/bin/env node
// The coverage of the code in TaiyakuKit that only an iOS build compiles, and its floor.
//
//   scripts/ios-simulator-coverage.mjs [simulator]
//
// Runs every test of the package on an iPhone simulator, given by name or UDID. No CI job does: the
// runner's sandbox blocks the simulator. Exits with 1 when a test failed, xcodebuild failed, a file is
// missing from the export or the total is under the floor, and with 2 when nothing was measured.
// docs/superpowers/specs/2026-12-30-ios-simulator-coverage-design.md says why it is built as it is.
import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import { existsSync, mkdirSync, openSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { basename, join } from 'node:path'

// Two points under a green run, rounded down. It is for the total alone: whole files have no test yet.
const FLOOR = 68

const USAGE = 'usage: scripts/ios-simulator-coverage.mjs [simulator]'
const SIMULATOR = 'iPhone 17 Pro'
const PACKAGE = join(import.meta.dirname, '../clients/ios/Packages/TaiyakuKit')
const WORK = join(PACKAGE, '.build/ios-simulator-coverage')
const LOCK = join(WORK, 'lock')
const HOLDER = join(WORK, 'lock.pid')
const LOG = join(WORK, 'xcodebuild.log')
const RESULT = join(WORK, 'tests.xcresult')
const DERIVED_DATA = join(WORK, 'derived-data')
const PROFILES = join(DERIVED_DATA, 'Build/ProfileData')
const PRODUCTS = join(DERIVED_DATA, 'Build/Products/Debug-iphonesimulator')

// Whether each holds in an iOS build and in a macOS one, both with DEBUG.
const CONDITIONS = new Map([
  ['os(iOS)', [true, false]],
  ['os(macOS)', [false, true]],
  ['canImport(UIKit)', [true, false]],
  ['canImport(AppKit)', [false, true]],
  ['canImport(ImageIO)', [true, true]],
  ['canImport(CoreGraphics)', [true, true]],
  ['canImport(AVFoundation)', [true, true]],
  ['DEBUG', [true, true]],
])

// A guess at a condition it does not know would move lines in or out of the figure without a word.
function evaluate(condition, place) {
  const terms = condition.replace(/\/\/.*$/, '').match(/\w+(\s*\(\s*\w+\s*\))?|&&|\|\||[!()]|\S/g) ?? []
  try {
    return [0, 1].map((build) => {
      const values = terms.map((term) => {
        if (/^(&&|\|\||[!()])$/.test(term)) return term
        return CONDITIONS.get(term.replace(/\s/g, ''))[build]
      })
      return Function(`return (${values.join(' ')})`)()
    })
  } catch {
    throw new Error(`${place} is a condition this script cannot read`)
  }
}

/** The numbers of the lines, from 1, whose `#if` conditions hold in an iOS build and not in a macOS one. */
export function iosOnlyLines(source, name) {
  const only = new Set()
  const open = []
  source.split(/\r?\n/).forEach((line, index) => {
    const directive = /^\s*#(if|elseif|else|endif)\b(.*)/.exec(line)
    if (directive === null) {
      const [ios, macos] = [0, 1].map((build) => open.every(({ holds }) => holds[build]))
      if (ios && !macos) only.add(index + 1)
      return
    }
    const [, word, condition] = directive
    const place = `${name}:${index + 1}: ${line.trim()}`
    if (word === 'if') {
      const holds = evaluate(condition, place)
      open.push({ place, holds, held: holds })
      return
    }
    const block = open.at(-1)
    if (block === undefined) throw new Error(`${place} has no #if`)
    if (word === 'endif') {
      open.pop()
      return
    }
    const next = word === 'else' ? [true, true] : evaluate(condition, place)
    block.holds = next.map((holds, build) => holds && !block.held[build])
    block.held = next.map((holds, build) => holds || block.held[build])
  })
  if (open.length > 0) throw new Error(`${open.at(-1).place} has no #endif`)
  return only
}

/** The iOS-only lines of each file that has any, by its path under `Sources/`. */
function iosOnlySources(packageRoot) {
  const sources = join(packageRoot, 'Sources')
  const names = readdirSync(sources, { recursive: true }).filter((name) => name.endsWith('.swift'))
  const lines = names.sort().map((name) => [name, iosOnlyLines(readFileSync(join(sources, name), 'utf8'), name)])
  return new Map(lines.filter(([, only]) => only.size > 0))
}

/** The highest count of each line in `only`, by file. Code in a closure has a record of its own as well. */
function countsIn(packageRoot, lcov, only) {
  // Not the whole path, which a link on the way to the package can spell in another way.
  const sources = `/${basename(packageRoot)}/Sources/`
  const counts = new Map()
  let name
  for (const line of lcov.split('\n')) {
    if (line.startsWith('SF:')) {
      name = line.split(sources)[1]
      if (only.has(name) && !counts.has(name)) counts.set(name, new Map())
    } else if (line.startsWith('DA:') && only.has(name)) {
      const [number, count] = line.slice(3).split(',').map(Number)
      const file = counts.get(name)
      if (only.get(name).has(number)) file.set(number, Math.max(file.get(number) ?? 0, count))
    }
  }
  return counts
}

const add = (parts) => ({
  covered: parts.reduce((sum, { covered }) => sum + covered, 0),
  count: parts.reduce((sum, { count }) => sum + count, 0),
})

const lowestFirst = (parts) =>
  parts.sort((a, b) => a.covered / a.count - b.covered / b.count || (a.name < b.name ? -1 : 1))

/**
 * The coverage of the iOS-only lines in an lcov export, with the files that have such lines and are absent
 * from it. `only` holds the lines as they were when the tests were built, where the sources can have
 * changed since.
 */
export function coverage(packageRoot, lcov, only = iosOnlySources(packageRoot)) {
  const counts = countsIn(packageRoot, lcov, only)
  const files = Array.from(counts, ([name, lines]) => {
    const hits = [...lines.values()]
    return { name, covered: hits.filter((count) => count > 0).length, count: hits.length }
  }).filter(({ count }) => count > 0)
  const byModule = Map.groupBy(files, ({ name }) => name.split('/')[0])
  const modules = Array.from(byModule, ([name, parts]) => ({ name, ...add(parts) }))
  const absent = [...only.keys()].filter((name) => !counts.has(name))
  return { total: add(files), modules: lowestFirst(modules), files: lowestFirst(files), absent }
}

// Rounded down, so that a total just under the floor does not read as the floor.
const percent = ({ covered, count }) => `${(Math.floor((covered * 10000) / count) / 100).toFixed(2)}%`

function printFigure({ total, modules, files }, { passed, skipped }) {
  const rows = [...modules, ...files]
  const width = (key) => Math.max(...rows.map((row) => String(row[key]).length))
  const [covered, count] = [width('covered'), width('count')]
  console.log(`\niOS-only lines: ${percent(total)} (${total.covered} of ${total.count}, ${files.length} files)`)
  console.log(`Tests: ${passed} passed, ${skipped} skipped`)
  for (const part of [modules, files]) {
    console.log()
    for (const row of part) {
      const lines = `${String(row.covered).padStart(covered)} of ${String(row.count).padStart(count)}`
      console.log(` ${percent(row).padStart(7)}  ${lines}  ${row.name}`)
    }
  }
}

function xcrun(...args) {
  try {
    // An export is far larger than what node reads by default.
    const options = { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024, stdio: ['ignore', 'pipe', 'inherit'] }
    return execFileSync('xcrun', args, options)
  } catch (error) {
    throw new Error(`xcrun ${args[0]} failed (${error.code ?? error.signal ?? error.status})`)
  }
}

function findSimulator(wanted) {
  const { devices } = JSON.parse(xcrun('simctl', 'list', 'devices', 'available', '--json'))
  const newestFirst = (a, b) => b.ios.localeCompare(a.ios, 'en', { numeric: true })
  // By its type, since a simulator can have any name.
  const iPhones = Object.entries(devices)
    .flatMap(([runtime, found]) => found.map((device) => ({ ...device, ios: runtime.split('.iOS-')[1]?.replaceAll('-', '.') })))
    .filter(({ deviceTypeIdentifier: type, ios }) => ios && type.includes('.SimDeviceType.iPhone-'))
    .sort(newestFirst)
  const simulator = iPhones.find(({ udid, name }) => udid === wanted || name === wanted)
  if (simulator) return simulator
  const list = iPhones.map(({ name, ios, udid }) => `\n  ${name}, iOS ${ios} (${udid})`)
  throw new Error(`no iPhone simulator is called "${wanted}" or has that UDID. There are:${list.join('') || ' none'}`)
}

const testBundles = () =>
  existsSync(PRODUCTS) ? readdirSync(PRODUCTS).filter((name) => name.endsWith('.xctest')).sort() : []

// A signal can reach this script alone, and xcodebuild would run on beside the next run. Ctrl-C reaches both,
// so xcodebuild can get it twice.
async function xcodebuild(args, options) {
  let isStopped = false
  let child
  const passOn = (signal) => {
    isStopped = true
    child.kill(signal)
  }
  const signals = ['SIGINT', 'SIGTERM', 'SIGHUP']
  for (const signal of signals) process.on(signal, passOn)
  try {
    child = spawn('xcodebuild', args, options)
    const [status, signal] = await once(child, 'exit')
    return { status, isStopped: isStopped || signal !== null }
  } catch (error) {
    throw new Error(`xcodebuild did not start (${error.code})`)
  } finally {
    for (const signal of signals) process.off(signal, passOn)
  }
}

// Holds WORK for one run until the lock is closed: a second run would remove what the first has measured so
// far. The lock is SQLite's because the system drops that when a process ends in any way, and never gives it
// to two starts. A file with a pid in it promises neither, so HOLDER only says whom to wait for.
async function claim() {
  // Not at the top, where an older Node would fail on it before it is told that it is too old.
  const { DatabaseSync } = await import('node:sqlite')
  mkdirSync(WORK, { recursive: true })
  const lock = new DatabaseSync(LOCK)
  try {
    lock.exec('BEGIN EXCLUSIVE')
  } catch (error) {
    lock.close()
    if (error.errstr !== 'database is locked') throw error
    const pid = existsSync(HOLDER) ? readFileSync(HOLDER, 'utf8') : ''
    throw new Error(`another run${pid && ` (pid ${pid})`} is using this worktree. Its lock is ${LOCK}`)
  }
  writeFileSync(HOLDER, String(process.pid))
  return lock
}

async function runTests({ udid }) {
  // What an earlier run measured must not be there to read when this one measures nothing.
  rmSync(RESULT, { recursive: true, force: true })
  rmSync(PROFILES, { recursive: true, force: true })
  // A test target that is gone leaves its bundle in the build, with the lines of the code it was built from.
  for (const name of testBundles()) rmSync(join(PRODUCTS, name), { recursive: true, force: true })
  const args = [
    ...['test', '-scheme', 'TaiyakuKit-Package', '-destination', `platform=iOS Simulator,id=${udid}`],
    ...['-derivedDataPath', DERIVED_DATA, '-resultBundlePath', RESULT],
    ...['-enableCodeCoverage', 'YES', '-parallel-testing-enabled', 'NO', 'CODE_SIGNING_ALLOWED=NO'],
  ]
  // xcodebuild hands these on to the tests, and they change which of them run.
  const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('TEST_RUNNER_')))
  const log = openSync(LOG, 'w')
  const { status, isStopped } = await xcodebuild(args, { cwd: PACKAGE, env, stdio: ['ignore', log, log] })
  // xcodebuild can catch a signal and end by itself, and then its log alone says that it was stopped.
  if (isStopped || /^\*\* \w+ INTERRUPTED \*\*$/m.test(readFileSync(LOG, 'utf8'))) throw new Error('the run was stopped')
  const summary = () => JSON.parse(xcrun('xcresulttool', 'get', 'test-results', 'summary', '--path', RESULT))
  const { totalTestCount = 0, testFailures = [], ...counts } = existsSync(RESULT) ? summary() : {}
  if (totalTestCount === 0) throw new Error(`no test ran, and xcodebuild ended with ${status}`)
  const failed = testFailures.map(({ targetName, testIdentifierString }) => `${targetName}/${testIdentifierString}`)
  return { status, passed: counts.passedTests, skipped: counts.skippedTests, failed: [...new Set(failed)] }
}

function exportCoverage({ udid }) {
  const profile = join(PROFILES, udid, 'Coverage.profdata')
  if (!existsSync(profile)) throw new Error('the run left no coverage profile')
  const bundles = testBundles()
  if (bundles.length === 0) throw new Error('the run left no test bundle')
  const [first, ...rest] = bundles.map((name) => join(PRODUCTS, name, basename(name, '.xctest')))
  return xcrun(
    ...['llvm-cov', 'export', '-format=lcov', '-instr-profile', profile],
    ...['-ignore-filename-regex', '(/SourcePackages/checkouts/|/TaiyakuKit/Tests/)'],
    ...[first, ...rest.flatMap((binary) => ['-object', binary])],
  )
}

function reasonsToFail({ status, failed }, { total, absent }) {
  const reasons = []
  const list = (names) => names.map((name) => `\n  ${name}`).join('')
  if (failed.length > 0) {
    reasons.push(`This figure does not count: ${failed.length} test(s) failed. The log is ${LOG}${list(failed)}`)
  } else if (status !== 0) {
    reasons.push(`This figure does not count: xcodebuild ended with ${status} and names no failed test. The log is ${LOG}`)
  }
  if (absent.length > 0) {
    reasons.push(
      `The figure leaves out ${absent.length} file(s) with iOS-only lines that are not in the export. They were not\n` +
        `built, or hold no code that runs:${list(absent)}`,
    )
  }
  if (total.covered * 100 < FLOOR * total.count) {
    reasons.push(
      `The total is under its floor: ${percent(total)} < ${FLOOR}%. Raise the coverage, or — if the drop is\n` +
        'deliberate and defensible — move FLOOR in this script and say why.',
    )
  }
  return reasons
}

async function main(args) {
  if (args.includes('--help') || args.includes('-h')) {
    console.log(USAGE)
    return
  }
  let lock
  try {
    if (args.length > 1 || args[0]?.startsWith('-')) throw new Error(USAGE)
    const only = iosOnlySources(PACKAGE)
    const simulator = findSimulator(args[0] ?? SIMULATOR)
    lock = await claim()
    console.log(`Testing on ${simulator.name}, iOS ${simulator.ios} (${simulator.udid}). This can take an hour.`)
    console.log(`The log is ${LOG}`)
    const tests = await runTests(simulator)
    const figure = coverage(PACKAGE, exportCoverage(simulator), only)
    if (figure.total.count === 0) throw new Error('the export has none of the iOS-only lines')
    printFigure(figure, tests)
    const reasons = reasonsToFail(tests, figure)
    if (reasons.length === 0) console.log(`\nNo test failed, and the total is not under its floor of ${FLOOR}%.`)
    for (const reason of reasons) console.error(`\n${reason}`)
    process.exitCode = reasons.length === 0 ? 0 : 1
  } catch (error) {
    console.error(`ios-simulator-coverage: nothing was measured: ${error.message}${lock ? `. The log is ${LOG}` : ''}`)
    process.exitCode = 2
  } finally {
    lock?.close()
  }
}

// An older Node does not know `import.meta.main`, and would end with 0 without having run a test.
if (import.meta.main === undefined) {
  console.error('ios-simulator-coverage: nothing was measured: this Node is too old. Use the version in .node-version')
  process.exitCode = 2
} else if (import.meta.main) await main(process.argv.slice(2))
