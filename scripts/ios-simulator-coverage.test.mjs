// Tests for scripts/ios-simulator-coverage.mjs, run as `node --test` (node's own runner, no install).
//
// The whole command runs in a process of its own, as a copy in a scratch tree, on stand-ins for Apple's
// programs. Its PATH holds those alone, so it cannot find a real one. No test reads the real package, or it
// would need a rule in scripts/ci-changes.mjs.
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { once } from 'node:events'
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { basename, dirname, join } from 'node:path'
import { afterEach, beforeEach, describe, test } from 'node:test'
import { setTimeout as sleep } from 'node:timers/promises'
import { coverage, iosOnlyLines } from './ios-simulator-coverage.mjs'

const SCRIPT = join(import.meta.dirname, 'ios-simulator-coverage.mjs')
const FLOOR = Number(/^const FLOOR = (\d+)$/m.exec(readFileSync(SCRIPT, 'utf8'))[1])

const PHONE = '00000000-0000-0000-0000-00000000AAAA'
const OTHER_PHONE = '00000000-0000-0000-0000-00000000BBBB'
const PAD = '00000000-0000-0000-0000-00000000CCCC'

const runtime = (version) => `com.apple.CoreSimulator.SimRuntime.iOS-${version}`
const device = (name, udid, type = 'iPhone-17-Pro') => ({
  name,
  udid,
  isAvailable: true,
  deviceTypeIdentifier: `com.apple.CoreSimulator.SimDeviceType.${type}`,
})

// ORDERS names a file that says what each stand-in finds or does. xcodebuild leaves what a real run leaves,
// and the others read that, so a run that leaves nothing gives them nothing to read.
const PRELUDE = `#!${process.execPath}
const { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } = require('node:fs')
const { basename, dirname, join } = require('node:path')
const args = process.argv.slice(2)
const orders = JSON.parse(readFileSync(process.env.ORDERS, 'utf8'))
const flag = (name) => args[args.indexOf(name) + 1]
const end = (why, code = 1) => { console.error(why); process.exit(code) }
const settings = Object.keys(process.env).filter((name) => /TAIYAKU_|TEST_RUNNER_/.test(name))
const log = (call) => appendFileSync(process.env.CALLS, JSON.stringify(call) + '\\n')
log({ program: basename(process.argv[1]), args, cwd: process.cwd(), settings })
`

const STAND_INS = {
  xcodebuild: `
const put = (path, text) => { mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, text) }
const { code = 0, tests = 3, passed = tests, skipped = 0, failures = [], leavesResult = true, leavesProfile = true, signal, says = '' } = orders
console.log('note: compiling')
if (orders.edits) writeFileSync(orders.edits, '')
if (existsSync(flag('-resultBundlePath'))) end('error: Existing file at -resultBundlePath', 64)
if (leavesResult) {
  const counts = { totalTestCount: tests, passedTests: passed, skippedTests: skipped }
  put(join(flag('-resultBundlePath'), 'summary.json'), JSON.stringify({ ...counts, testFailures: failures }))
}
const build = join(flag('-derivedDataPath'), 'Build')
const udid = flag('-destination').split('id=')[1]
if (leavesProfile) put(join(build, 'ProfileData', udid, 'Coverage.profdata'), orders.export)
const { bundles = ['OneTests', 'TwoTests'] } = orders
for (const name of bundles) put(join(build, 'Products/Debug-iphonesimulator', name + '.xctest', name), '')
console.log(says)
if (signal) {
  process.kill(process.pid, signal)
  setInterval(() => {}, 1000)
} else if (orders.waits) {
  // Ends a while after the signal and as after a good run, and by itself once a failed test has cleaned up.
  const finish = () => { log({ program: 'end' }); process.exit(0) }
  for (const name of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(name, () => { log({ program: 'signal', name }); setTimeout(finish, 200) })
  }
  setInterval(() => existsSync(process.env.ORDERS) || process.exit(1), 100)
  log({ program: 'ready' })
} else process.exitCode = code
`,
  xcrun: `
const [tool] = args
if (tool === 'simctl' && args.slice(1).join(' ') === 'list devices available --json') {
  console.log(JSON.stringify({ devices: orders.devices }))
} else if (tool === 'xcresulttool' && args.slice(1, 4).join(' ') === 'get test-results summary') {
  process.stdout.write(readFileSync(join(flag('--path'), 'summary.json')))
} else if (tool === 'llvm-cov' && args[1] === 'export' && args[2] === '-format=lcov') {
  const ignored = new RegExp(flag('-ignore-filename-regex'))
  const records = readFileSync(flag('-instr-profile'), 'utf8').split(/(?=^SF:)/m)
  process.stdout.write(records.filter((text) => !ignored.test(text.split('\\n')[0])).join(''))
} else end('xcrun did not expect: ' + args.join(' '))
`,
}

let scratch
let kit
let env

const at = (path) => join(scratch, path)
const work = (path) => join(kit, '.build/ios-simulator-coverage', path)

function put(path, text, mode) {
  mkdirSync(dirname(path), { recursive: true })
  writeFileSync(path, text, { mode })
}

const source = (name, text) => put(join(kit, 'Sources', name), text)

/** One file's record, with the counts of its lines from `first` on. */
const record = (name, counts, first = 2) =>
  [
    `SF:/another/way/to/TaiyakuKit/Sources/${name}`,
    ...counts.map((count, i) => `DA:${first + i},${count}`),
    'end_of_record\n',
  ].join('\n')

/** A file of `count` iOS-only lines and one other, and its record with `covered` of them covered. */
function iosFile(name, covered, count) {
  source(name, ['#if os(iOS)', ...Array(count).fill('work()'), '#endif', 'work()'].join('\n'))
  const counts = Array.from({ length: count }, (_, i) => (i < covered ? 4 : 0))
  return record(name, counts) + record(name, [0], count + 3)
}

function order(orders) {
  const devices = { [runtime('26-5')]: [device('iPhone 17 Pro', PHONE), device('Desk', PAD, 'iPad-Pro-13-inch-M5')] }
  writeFileSync(at('orders'), JSON.stringify({ devices, ...orders }))
}

function run(...args) {
  writeFileSync(at('calls'), '')
  const script = at('scripts/ios-simulator-coverage.mjs')
  const { status, stdout, stderr } = spawnSync(process.execPath, [script, ...args], { cwd: scratch, env, encoding: 'utf8' })
  return { status, output: stdout + stderr }
}

function calls(program) {
  const all = readFileSync(at('calls'), 'utf8').split('\n').filter(Boolean)
  return all.map((line) => JSON.parse(line)).filter((call) => call.program === program)
}

function measuresNothing({ status, output }) {
  assert.equal(status, 2, output)
  assert.doesNotMatch(output, /%/)
}

beforeEach(() => {
  scratch = realpathSync(mkdtempSync(join(tmpdir(), 'ios-simulator-coverage-')))
  kit = at('clients/ios/Packages/TaiyakuKit')
  env = { PATH: at('bin'), HOME: at('home'), TMPDIR: scratch, ORDERS: at('orders'), CALLS: at('calls') }
  for (const [name, text] of Object.entries(STAND_INS)) put(at(`bin/${name}`), PRELUDE + text, 0o755)
  put(at('scripts/ios-simulator-coverage.mjs'), readFileSync(SCRIPT))
  mkdirSync(join(kit, 'Sources'), { recursive: true })
})

afterEach(() => rmSync(scratch, { recursive: true, force: true }))

describe('the lines that only an iOS build compiles', () => {
  const only = (...lines) => [...iosOnlyLines(lines.join('\n'), 'Name.swift')]

  for (const [what, lines, want] of [
    ['canImport(UIKit)', ['a', '#if canImport(UIKit)', 'b', '#endif', 'c'], [3]],
    ['os(iOS)', ['#if os(iOS)', 'a', 'b', '#endif'], [2, 3]],
    ['DEBUG and UIKit', ['#if DEBUG && canImport(UIKit)', 'a', '#endif'], [2]],
    ['the #else of os(macOS)', ['#if os(macOS)', 'a', '#else', 'b', '#endif'], [4]],
    ['os(iOS) inside DEBUG', ['#if DEBUG', 'a', '  #if os(iOS)', '  b', '  #endif', 'c', '#endif'], [4]],
    ['a comment after the condition', ['#if !os(macOS) // not on a Mac', 'a', '#endif // !os(macOS)'], [2]],
    ['parentheses', ['#if (os(iOS) || os(macOS)) && !canImport(AppKit)', 'a', '#endif'], [2]],
    ['lines that end as on Windows', ['#if os(iOS) // here\r', 'a\r', '#endif\r'], [2]],
  ]) {
    test(`${what}: they are`, () => assert.deepEqual(only(...lines), want))
  }

  for (const [what, lines] of [
    ['DEBUG', ['#if DEBUG', 'a', '#endif']],
    ['a framework that both have', ['#if canImport(ImageIO)', 'a', '#endif']],
    ['the #else of canImport(UIKit)', ['#if canImport(UIKit)', '#else', 'a', '#endif']],
    ['either system', ['#if os(iOS) || os(macOS)', 'a', '#endif']],
    ['no condition', ['a', 'b']],
  ]) {
    test(`${what}: they are not`, () => assert.deepEqual(only(...lines), []))
  }

  test('an #elseif holds only where no branch before it did', () => {
    // An iOS build takes the first branch, so the second is left to a macOS one, and the last to neither.
    assert.deepEqual(only('#if os(iOS)', 'a', '#elseif DEBUG', 'b', '#else', 'c', '#endif'), [2])
    assert.deepEqual(only('#if os(macOS)', 'a', '#elseif DEBUG', 'b', '#else', 'c', '#endif'), [4])
  })

  for (const [what, line, condition] of [
    ['a flag', '#if FEATURE', 'FEATURE'],
    ['an unknown framework', '#if canImport(Unknown)', 'canImport(Unknown)'],
    ['a condition that goes on in the next line', '#if os(iOS) ||', 'os(iOS) ||'],
    ['no condition', '#if', ''],
    ['no #endif', '#if os(iOS)', 'os(iOS)'],
  ]) {
    test(`${what} stops it, with the place and the condition`, () => {
      const lines = ['a', 'b', line, 'c', ...(what === 'no #endif' ? [] : ['#endif'])]
      assert.throws(
        () => only(...lines),
        ({ message }) => message.includes('Name.swift:3:') && message.includes(`#if ${condition}`.trim()),
      )
    })
  }

  for (const word of ['#elseif os(iOS)', '#else', '#endif']) {
    test(`${word} without an #if stops it`, () => assert.throws(() => only('a', 'b', word), /Name\.swift:3:/))
  }
})

describe('the coverage of those lines', () => {
  test('a line that two records give is counted once, by its highest count', () => {
    const report = iosFile('Engine/Page.swift', 0, 2) + record('Engine/Page.swift', [4]) + record('Engine/Page.swift', [0])
    assert.deepEqual(coverage(kit, report).total, { covered: 1, count: 2 })
  })

  test('a file with iOS-only lines that the export lacks is absent, and one without them is not', () => {
    const report = iosFile('Engine/Page.swift', 1, 2)
    iosFile('Engine/Gone.swift', 1, 1)
    source('Engine/Both.swift', 'work()')
    source('Engine/Notes.txt', '#if FEATURE')
    const { files, absent } = coverage(kit, report)
    assert.deepEqual(absent, ['Engine/Gone.swift'])
    assert.deepEqual(files, [{ name: 'Engine/Page.swift', covered: 1, count: 2 }])
  })
})

describe('the command', () => {
  /** An export with `covered` of `count` iOS-only lines covered. */
  const report = (covered = 1, count = 1) => iosFile('Engine/Page.swift', covered, count)

  test('a green run gives the total, the modules and the files, the lowest first', () => {
    order({ export: iosFile('UI/Bar.swift', 9, 10) + iosFile('UI/Dark.swift', 0, 1) + iosFile('Engine/Page.swift', 99, 99) })
    const { status, output } = run()
    assert.equal(status, 0, output)
    const figure = [
      'iOS-only lines: 98.18% (108 of 110, 3 files)',
      'Tests: 3 passed, 0 skipped',
      '',
      '  81.81%   9 of 11  UI',
      ' 100.00%  99 of 99  Engine',
      '',
      '   0.00%   0 of  1  UI/Dark.swift',
      '  90.00%   9 of 10  UI/Bar.swift',
      ' 100.00%  99 of 99  Engine/Page.swift',
    ]
    assert.ok(output.includes(figure.join('\n')), output)
    assert.ok(output.includes(work('xcodebuild.log')), output)
    assert.match(output, /iPhone 17 Pro/)
    assert.match(readFileSync(work('xcodebuild.log'), 'utf8'), /compiling/)
  })

  test('it runs every test of the package on the simulator, and reads every test bundle', () => {
    order({ export: report() })
    const { status, output } = run()
    assert.equal(status, 0, output)
    const [{ args, cwd }, ...more] = calls('xcodebuild')
    assert.equal(more.length, 0)
    assert.equal(cwd, kit)
    assert.deepEqual(args, [
      ...['test', '-scheme', 'TaiyakuKit-Package', '-destination', `platform=iOS Simulator,id=${PHONE}`],
      ...['-derivedDataPath', work('derived-data'), '-resultBundlePath', work('tests.xcresult')],
      ...['-enableCodeCoverage', 'YES', '-parallel-testing-enabled', 'NO', 'CODE_SIGNING_ALLOWED=NO'],
    ])
    const build = work('derived-data/Build')
    const binary = (name) => `${build}/Products/Debug-iphonesimulator/${name}.xctest/${name}`
    assert.deepEqual(calls('xcrun').at(-1).args, [
      ...['llvm-cov', 'export', '-format=lcov'],
      ...['-instr-profile', `${build}/ProfileData/${PHONE}/Coverage.profdata`],
      ...['-ignore-filename-regex', '(/SourcePackages/checkouts/|/TaiyakuKit/Tests/)'],
      ...[binary('OneTests'), '-object', binary('TwoTests')],
    ])
  })

  test('it says how many tests passed and how many were skipped', () => {
    order({ export: report(), tests: 9, passed: 5, skipped: 4 })
    const { status, output } = run()
    assert.equal(status, 0, output)
    assert.match(output, /^Tests: 5 passed, 4 skipped$/m)
  })

  test('a clone below directories called checkouts and Tests is measured', () => {
    order({ export: report().replaceAll('/another/way/', '/checkouts/Tests/') })
    const { status, output } = run()
    assert.equal(status, 0, output)
    assert.match(output, /\(1 of 1, 1 files\)/)
  })

  test('a total just under the floor fails, and is not shown as the floor', () => {
    order({ export: report(FLOOR * 1000 - 4, 100000) })
    const { status, output } = run()
    assert.equal(status, 1, output)
    assert.ok(output.includes(`${FLOOR - 1}.99% < ${FLOOR}%`), output)
    assert.ok(!output.includes(`${FLOOR}.00%`), output)
  })

  test('a total at the floor passes', () => {
    order({ export: report(FLOOR, 100) })
    const { status, output } = run()
    assert.equal(status, 0, output)
    assert.ok(output.includes(`${FLOOR}.00%`), output)
  })

  test('a failed test fails the command above the floor too, and is named once', () => {
    const failure = { targetName: 'OneTests', testIdentifierString: 'PageTests/turns()' }
    order({ export: report(), code: 65, failures: [failure, failure] })
    const { status, output } = run()
    assert.equal(status, 1, output)
    assert.match(output, /iOS-only lines: 100\.00%/)
    assert.match(output, /This figure does not count: 1 test\(s\) failed/)
    assert.equal(output.split('OneTests/PageTests/turns()').length, 2, output)
  })

  test('xcodebuild fails after its tests and names none: the command fails and points at the log', () => {
    order({ export: report(), code: 65 })
    const { status, output } = run()
    assert.equal(status, 1, output)
    const why = output.split('This figure does not count')[1]
    assert.ok(why?.includes('65') && why.includes(work('xcodebuild.log')), output)
  })

  test('every reason to fail is given', () => {
    const failure = { targetName: 'OneTests', testIdentifierString: 'PageTests/turns()' }
    order({ export: report(0), code: 65, failures: [failure] })
    iosFile('Engine/Gone.swift', 0, 1)
    const { status, output } = run()
    assert.equal(status, 1, output)
    for (const reason of ['PageTests/turns()', 'Engine/Gone.swift', `0.00% < ${FLOOR}%`]) assert.ok(output.includes(reason), output)
  })

  test('a file that is absent from the export fails the command and is named', () => {
    order({ export: report() })
    iosFile('Engine/Gone.swift', 0, 1)
    const { status, output } = run()
    assert.equal(status, 1, output)
    assert.match(output, /or hold no code that runs:\n {2}Engine\/Gone\.swift/)
  })

  // Each of these leaves something out that a real run writes, and the run before it left all of it.
  for (const [what, orders] of [
    ['a failed build', { code: 65, tests: 0, leavesProfile: false }],
    ['a failed build that leaves no result', { code: 65, leavesResult: false, leavesProfile: false }],
    ['a run that leaves no profile', { leavesProfile: false }],
    ['a run that a signal ended', { signal: 'SIGTERM' }],
    ['a run whose log says BUILD INTERRUPTED', { code: 75, says: '** BUILD INTERRUPTED **' }],
    ['a run whose log says TEST INTERRUPTED', { code: 75, says: '** TEST INTERRUPTED **' }],
    ['a run that leaves no test bundle', { bundles: [] }],
    ['a run without a test', { tests: 0 }],
    ['an export without one of the lines', { export: '' }],
  ]) {
    test(`${what} gives no figure after a green run, and points at the log`, () => {
      const green = { export: report() }
      order(green)
      assert.equal(run().status, 0)
      order({ ...green, ...orders })
      const result = run()
      measuresNothing(result)
      assert.ok(result.output.split(work('xcodebuild.log')).length > 2, result.output)
    })
  }

  test('a second run keeps the build', () => {
    order({ export: report() })
    assert.equal(run().status, 0)
    put(work('derived-data/Build/Products/kept'), '')
    assert.equal(run().status, 0)
    assert.ok(existsSync(work('derived-data/Build/Products/kept')))
  })

  test('the bundle of a test target that is gone is not read', () => {
    const exported = () => calls('xcrun').at(-1).args.filter((arg) => arg.includes('.xctest')).map((arg) => basename(arg))
    order({ export: report(), bundles: ['GoneTests', 'OneTests'] })
    assert.equal(run().status, 0)
    assert.deepEqual(exported(), ['GoneTests', 'OneTests'])
    order({ export: report(), bundles: ['OneTests'] })
    assert.equal(run().status, 0)
    assert.deepEqual(exported(), ['OneTests'])
  })

  /** Starts the command in a process group of its own, and waits until xcodebuild is running its tests. */
  async function startAndWait() {
    order({ export: report(), waits: true })
    writeFileSync(at('calls'), '')
    const options = { cwd: scratch, env, detached: true, stdio: ['ignore', 'pipe', 'pipe'] }
    const child = spawn(process.execPath, [at('scripts/ios-simulator-coverage.mjs')], options)
    const started = { child, output: '', ended: once(child, 'close') }
    for (const stream of [child.stdout, child.stderr]) stream.on('data', (part) => (started.output += part))
    for (const end = Date.now() + 20_000; calls('ready').length === 0; await sleep(10)) {
      assert.ok(Date.now() < end, `xcodebuild never ran: ${started.output}`)
    }
    return started
  }

  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    test(`${signal} to the command alone stops xcodebuild, and the command waits for its end`, { timeout: 30_000 }, async () => {
      const started = await startAndWait()
      started.child.kill(signal)
      const [status] = await started.ended
      measuresNothing({ status, output: started.output })
      assert.match(started.output, /the run was stopped/)
      assert.deepEqual(calls('signal').map(({ name }) => name), [signal])
      assert.equal(calls('end').length, 1)
    })
  }

  test('Ctrl-C, which reaches both, stops the run in the same way', { timeout: 30_000 }, async () => {
    const started = await startAndWait()
    process.kill(-started.child.pid, 'SIGINT')
    const [status] = await started.ended
    measuresNothing({ status, output: started.output })
    assert.match(started.output, /the run was stopped/)
    assert.equal(calls('end').length, 1)
  })

  test('a second start during a run is refused, and leaves the run what it has and its lock', { timeout: 30_000 }, async () => {
    const started = await startAndWait()
    order({ export: report() })
    const left = () => readdirSync(work(''), { recursive: true }).sort()
    const before = left()
    for (const start of ['the second', 'the third']) {
      const result = run()
      measuresNothing(result)
      assert.ok(result.output.includes(`(pid ${started.child.pid})`), `${start}: ${result.output}`)
      assert.ok(result.output.includes(work('lock')), result.output)
      assert.deepEqual(calls('xcodebuild'), [], start)
      assert.deepEqual(left(), before, start)
    }
    assert.match(readFileSync(work('xcodebuild.log'), 'utf8'), /compiling/)
    started.child.kill('SIGTERM')
    await started.ended
  })

  test('a run that was killed does not block the next, nor does a new process with its pid', { timeout: 30_000 }, async () => {
    const started = await startAndWait()
    process.kill(-started.child.pid, 'SIGKILL')
    await started.ended
    order({ export: report() })
    assert.equal(readFileSync(work('lock.pid'), 'utf8'), String(started.child.pid))
    writeFileSync(work('lock.pid'), String(process.pid))
    const { status, output } = run()
    assert.equal(status, 0, output)
  })

  test('a run gives up its lock when it passes, fails, measures nothing or is stopped', { timeout: 30_000 }, async () => {
    for (const [orders, want] of [[{}, 0], [{ code: 65 }, 1], [{ tests: 0 }, 2]]) {
      order({ export: report(), ...orders })
      const { status, output } = run()
      assert.equal(status, want, output)
    }
    const started = await startAndWait()
    started.child.kill('SIGTERM')
    await started.ended
    order({ export: report() })
    const { status, output } = run()
    assert.equal(status, 0, output)
  })

  test('without xcodebuild it measures nothing and says so', () => {
    order({ export: report() })
    rmSync(at('bin/xcodebuild'))
    const result = run()
    measuresNothing(result)
    assert.match(result.output, /xcodebuild did not start \(ENOENT\)/)
  })

  test('a source that changes during the run is measured as it was built', () => {
    order({ export: report(), edits: join(kit, 'Sources/Engine/Page.swift') })
    const { status, output } = run()
    assert.equal(status, 0, output)
    assert.match(output, /\(1 of 1, 1 files\)/)
  })

  test('an unreadable condition stops it before the tests', () => {
    order({ export: report() })
    source('Engine/Odd.swift', 'a\n#if FEATURE\n#endif')
    const result = run()
    measuresNothing(result)
    assert.match(result.output, /Engine\/Odd\.swift:2: .*FEATURE/)
    assert.deepEqual(calls('xcodebuild'), [])
  })

  for (const [what, ...args] of [
    ['an unknown name', 'iPhone 3G'],
    ['an iPad by its name', 'Desk'],
    ['an iPad by its UDID', PAD],
    ['two simulators', 'iPhone 17 Pro', PHONE],
  ]) {
    test(`${what} stops it before the tests`, () => {
      order({ export: report() })
      const result = run(...args)
      measuresNothing(result)
      if (args.length === 1) assert.ok(result.output.includes(PHONE), result.output)
      assert.deepEqual(calls('xcodebuild'), [])
    })
  }

  for (const [arg, want] of [['--help', 0], ['-h', 0], ['--simulator', 2]]) {
    test(`${arg} gives the usage and ${want}, and looks for no simulator`, () => {
      order({ export: report() })
      const { status, output } = run(arg)
      assert.equal(status, want, output)
      assert.match(output, /usage: scripts\/ios-simulator-coverage\.mjs \[simulator\]/)
      assert.deepEqual(calls('xcrun'), [])
    })
  }

  test('a Node without import.meta.main measures nothing and says so', () => {
    order({ export: report() })
    put(at('scripts/ios-simulator-coverage.mjs'), readFileSync(SCRIPT, 'utf8').replaceAll('import.meta.main', 'undefined'))
    const result = run()
    measuresNothing(result)
    assert.match(result.output, /\.node-version/)
  })

  test('of two simulators with one name it takes the newest iOS, and a UDID takes the one it names', () => {
    const devices = {
      [runtime('26-10')]: [device('iPhone 17 Pro', OTHER_PHONE)],
      [runtime('26-5')]: [device('iPhone 17 Pro', PHONE)],
    }
    const chosen = (...args) => {
      const { status, output } = run(...args)
      assert.equal(status, 0, output)
      return calls('xcodebuild')[0].args[4]
    }
    order({ export: report(), devices })
    assert.equal(chosen(), `platform=iOS Simulator,id=${OTHER_PHONE}`)
    assert.equal(chosen(PHONE), `platform=iOS Simulator,id=${PHONE}`)
    order({ export: report(), devices: Object.fromEntries(Object.entries(devices).reverse()) })
    assert.equal(chosen('iPhone 17 Pro'), `platform=iOS Simulator,id=${OTHER_PHONE}`)
  })

  test('no setting for the tests reaches xcodebuild, and the others do', () => {
    order({ export: report() })
    env.TEST_RUNNER_TAIYAKU_SKIP_LOOPBACK_TESTS = '1'
    env.TEST_RUNNER_FUZZ_BOOK = '1'
    env.TAIYAKU_OTHER = '1'
    const { status, output } = run()
    assert.equal(status, 0, output)
    assert.deepEqual(calls('xcodebuild')[0].settings, ['TAIYAKU_OTHER'])
  })
})
