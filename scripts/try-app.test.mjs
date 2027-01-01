// Tests for scripts/try-app.mjs, run as `node --test` (node's own runner, no install).
// The whole command runs in a process of its own, in a scratch repository, on stand-ins for every Apple
// program. Its PATH holds those and git alone, so it cannot find a real one.
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import {
  appendFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { afterEach, beforeEach, describe, test } from 'node:test'
import { setTimeout as sleep } from 'node:timers/promises'
import { turnOn } from './try-server.mjs'

const SCRIPTS = ['try-app.mjs', 'try-app-claims.mjs', 'try-server.mjs', 'try-proxy.mjs']
const RENDERER = 'clients/ios/scripts/render-app-icon.sh'
const MIGRATIONS = 'clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift'
const GIT = execFileSync('/bin/sh', ['-c', 'command -v git'], { encoding: 'utf8' }).trim()

const REGULAR = 'com.example.taiyaku'
const BLUE_ICON = '#2f78d6,#2563b8,#1b4f99,#84baff'
const TEAL_ICON = '#14897d,#0f766e,#0a5c55,#32ccb4'

// Each stand-in logs what it was called with, and refuses arguments the command has no reason to give.
// TRY_ORDERS names a file that says what goes wrong, and a step told to wait does so until that changes.
// TRY_DEVICE names one that lists the apps on the device.
const PRELUDE = `#!${process.execPath}
const { execFileSync } = require('node:child_process')
const { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } = require('node:fs')
const { basename, join } = require('node:path')
const args = process.argv.slice(2)
const program = basename(process.argv[1])
const orders = () => JSON.parse(readFileSync(process.env.TRY_ORDERS, 'utf8'))
const settings = Object.fromEntries(Object.entries(process.env).filter(([name]) => name.startsWith('TAIYAKU_')))
const forGit = Object.keys(process.env).filter((name) => name.startsWith('GIT_')).sort()
const log = (more) => {
  const call = { program, args, cwd: process.cwd(), pid: process.pid, settings, forGit, ...more }
  appendFileSync(process.env.TRY_LOG, JSON.stringify(call) + '\\n')
}
const end = (why, code = 1) => { console.error(why); process.exit(code) }
const expect = (isExpected) => { if (!isExpected) end(program + ' did not expect: ' + args.join(' ')) }
const installed = () => JSON.parse(readFileSync(process.env.TRY_DEVICE, 'utf8'))
const waitAt = (step) => {
  while (orders()[step] === 'wait') Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20)
}
`

const STAND_INS = {
  xcodegen: `
expect(args.join(' ') === 'generate --spec clients/ios/project.yml' && existsSync(args[2]))
log()
execFileSync('./scripts/render-app-icon.sh', { cwd: 'clients/ios', stdio: 'inherit' })
`,
  // Writes the Info.plist as JSON, with what inject-build-info.sh puts in it. That script sees a variable
  // of the environment as it sees a build setting.
  xcodebuild: `
expect(args[0] === '-project' && args.at(-1) === 'build')
const flag = (name) => args[args.indexOf(name) + 1]
const setting = (name) =>
  args.find((arg) => arg.startsWith(name + '='))?.slice(name.length + 1) ?? process.env[name]
const git = (...args) => execFileSync('git', args, { encoding: 'utf8' }).trim()
log({ icon: readFileSync('clients/ios/.build/icon', 'utf8') })
console.log('note: compiling')
waitAt('build')
const isForDevice = flag('-destination').startsWith('id=')
const { build, plist, without = [], devices = ['DEVICE-1'] } = { ...orders(), ...(isForDevice && orders().again) }
if (build === 'fail') {
  for (let i = 0; i < 2; i++) console.error("/src/App.swift:3:1: error: cannot find 'x' in scope")
  end('** BUILD FAILED **', 65)
}
if (orders().adds) appendFileSync('${MIGRATIONS}', 'migrator.registerMigration("' + orders().adds + '") { db in }\\n')
const app = join(flag('-derivedDataPath'), 'Build/Products/Release-iphoneos/Taiyaku.app')
mkdirSync(app, { recursive: true })
const info = {
  CFBundleIdentifier: setting('PRODUCT_BUNDLE_IDENTIFIER'),
  CFBundleDisplayName: setting('INFOPLIST_KEY_CFBundleDisplayName'),
  CFBundleURLTypes: setting('TAIYAKU_TRY_LANE') ? undefined : [{ CFBundleURLSchemes: ['taiyaku'] }],
  TaiyakuGitCommit: setting('TAIYAKU_COMMIT') ?? git('rev-parse', 'HEAD'),
  TaiyakuGitDirty: git('status', '--porcelain', '--untracked-files=no') !== '',
  TaiyakuTryLane: setting('TAIYAKU_TRY_LANE'),
  TaiyakuTryAccent: setting('TAIYAKU_TRY_ACCENT'),
  TaiyakuTryReaderAccent: setting('TAIYAKU_TRY_READER_ACCENT'),
  ...plist,
}
for (const key of without) delete info[key]
writeFileSync(join(app, 'Info.plist'), JSON.stringify(info))
if (isForDevice && !orders().unregistered) devices.push(flag('-destination').slice(3))
const date = (key, day) => '<key>' + key + '</key>\\n\\t<date>' + day + 'T12:00:00Z</date>'
const listed = devices.map((device) => '\\t<string>' + device + '</string>')
const profile = [
  date('CreationDate', '2026-12-23'),
  date('ExpirationDate', '2026-12-30'),
  ...['<key>ProvisionedDevices</key>', '<array>', ...listed, '</array>'],
]
writeFileSync(join(app, 'embedded.mobileprovision'), '<dict>\\n\\t' + profile.join('\\n\\t') + '\\n</dict>\\n')
`,
  plutil: `
expect(args.length === 5 && args.slice(0, 4).join(' ') === '-convert json -o -')
process.stdout.write(readFileSync(args[4]))
`,
  security: `
expect(args.length === 4 && args.slice(0, 3).join(' ') === 'cms -D -i')
process.stdout.write(readFileSync(args[3]))
`,
  xcrun: `
const [, , action, , , device, , , target, id = target, , file] = args
const on = ' --device DEVICE-1 --timeout 600 '
const forms = {
  info: 'devicectl device info apps' + on + '--bundle-id ' + id + ' --json-output ' + file,
  install: 'devicectl device install app' + on + target,
  uninstall: 'devicectl device uninstall app' + on + target,
}
expect(args.join(' ') === forms[action])
const app = action === 'install' ? JSON.parse(readFileSync(join(target, 'Info.plist'))).CFBundleIdentifier : id
log({ action, device, id: app })
waitAt(action)
if (orders()[action] === 'fail') end('ERROR: ' + action + ': The device is locked.')
const others = installed().filter((other) => other !== app)
const isThere = others.length < installed().length
if (action === 'info') {
  const apps = isThere ? [{ bundleIdentifier: app }] : []
  writeFileSync(file, JSON.stringify({ info: { outcome: 'success' }, result: orders().result ?? { apps } }))
} else if (action === 'install') {
  writeFileSync(process.env.TRY_DEVICE, JSON.stringify([...others, app]))
} else {
  if (!isThere) end('ERROR: ' + app + ' is not installed.')
  writeFileSync(process.env.TRY_DEVICE, JSON.stringify(others))
}
`,
}

// Leaves the icons' colour where the stand-in for xcodebuild reads it.
const RENDER = `
expect(args.length === 0)
const icon = process.env.TAIYAKU_TRY_ICON ?? ''
log({ icon })
if (icon === '' && orders().render === 'fail') end('no renderer')
mkdirSync(join(__dirname, '../.build'), { recursive: true })
writeFileSync(join(__dirname, '../.build/icon'), icon)
`

let scratch
let root
let env
let runs

const at = (path) => join(scratch, path)
const git = (cwd, ...args) => execFileSync(GIT, args, { cwd, env, encoding: 'utf8' }).trim()

function put(path, text, mode) {
  mkdirSync(dirname(path), { recursive: true })
  writeFileSync(path, text, { mode })
}

// Renamed into place, because a stand-in that waits reads it over and over.
function order(orders) {
  writeFileSync(at('orders.new'), JSON.stringify(orders))
  renameSync(at('orders.new'), at('orders'))
}

const deviceHas = (...ids) => writeFileSync(at('device'), JSON.stringify(ids))

const migrationsAre = (...names) =>
  put(join(root, MIGRATIONS), names.map((name) => `migrator.registerMigration("${name}") { db in }\n`).join(''))

function commit(cwd, message, ...options) {
  git(cwd, 'add', '--all')
  git(cwd, 'commit', '--quiet', '--message', message, ...options)
  return git(cwd, 'rev-parse', 'HEAD')
}

beforeEach(() => {
  // Real, as the claims keep a worktree: macOS's temporary directory is behind a link.
  scratch = realpathSync(mkdtempSync(join(tmpdir(), 'try-app-')))
  root = at('repo')
  runs = []
  // Nothing of the caller's: a hook's GIT_DIR would lead git to this repository.
  env = {
    PATH: at('bin'),
    HOME: at('home'),
    TMPDIR: scratch,
    TZ: 'UTC',
    XDG_CACHE_HOME: at('cache'),
    XDG_CONFIG_HOME: at('config'),
    XDG_STATE_HOME: at('state'),
    GIT_CONFIG_GLOBAL: at('gitconfig'),
    GIT_CONFIG_NOSYSTEM: '1',
    TRY_DEVICE: at('device'),
    TRY_LOG: at('log'),
    TRY_ORDERS: at('orders'),
  }
  order({})
  deviceHas()
  put(at('gitconfig'), '[user]\nname = A\nemail = a@example.com\n[gc]\nauto = 0\n[maintenance]\nauto = false\n')
  put(at('bin/git'), `#!/bin/sh\necho "$*" >>"$TRY_LOG-git"\nexec '${GIT}' "$@"\n`, 0o755)
  for (const [name, text] of Object.entries(STAND_INS)) put(at(`bin/${name}`), PRELUDE + text, 0o755)
  const settings = { team: 'TEAM123456', device: 'DEVICE-1', bundleId: REGULAR }
  put(at('config/taiyaku/try-app.json'), JSON.stringify(settings))

  for (const name of SCRIPTS) cpSync(join(import.meta.dirname, name), join(root, 'scripts', name))
  put(join(root, 'clients/ios/project.yml'), '')
  put(join(root, RENDERER), PRELUDE + RENDER, 0o755)
  put(join(root, '.gitignore'), 'clients/ios/.build/\n')
  migrationsAre('v1_initial', 'v2_more')
  git(scratch, 'init', '--quiet', '--bare', '--initial-branch', 'main', 'origin.git')
  git(root, 'init', '--quiet', '--initial-branch', 'main')
  commit(root, 'First')
  git(root, 'remote', 'add', 'origin', at('origin.git'))
  git(root, 'push', '--quiet', 'origin', 'main')
  git(root, 'checkout', '--quiet', '-b', 'ios/Lane')
})

afterEach(async () => {
  for (const { child, ended } of runs) {
    child.kill('SIGKILL')
    await ended
  }
  // A stand-in that still waits ends when its orders are gone.
  rmSync(scratch, { recursive: true, force: true })
})

const start = (...args) => startIn(root, ...args)

function startIn(worktree, ...args) {
  const options = { cwd: worktree, env, stdio: ['ignore', 'pipe', 'pipe'] }
  const child = spawn(process.execPath, [join(worktree, 'scripts/try-app.mjs'), ...args], options)
  const run = { child, out: '', ended: once(child, 'close') }
  for (const stream of [child.stdout, child.stderr]) stream.on('data', (part) => (run.out += part))
  runs.push(run)
  return run
}

async function endOf(run) {
  const [code] = await run.ended
  return { code, out: run.out }
}

async function endsWith(expected, args) {
  const { code, out } = await endOf(start(...args))
  assert.equal(code, expected, out)
  return out
}

const succeeds = (...args) => endsWith(0, args)
const fails = (...args) => endsWith(1, args)

async function until(what, met) {
  for (const end = Date.now() + 20_000; Date.now() < end; await sleep(10)) if (met()) return
  assert.fail(`never ${what}: ${runs.map(({ out }) => out).join('\n')}`)
}

function calls(program) {
  if (!existsSync(env.TRY_LOG)) return []
  const all = readFileSync(env.TRY_LOG, 'utf8').trim().split('\n').map((line) => JSON.parse(line))
  return program === undefined ? all : all.filter((call) => call.program === program)
}

const forget = () => rmSync(env.TRY_LOG, { force: true })
const builds = () => calls('xcodebuild')
const icons = () => calls('render-app-icon.sh').map(({ icon }) => icon)
const onDevice = () => calls('xcrun').map(({ action, id }) => `${action} ${id}`)

const claimsFile = () => at('state/taiyaku/try-apps.json')
const claims = () => JSON.parse(readFileSync(claimsFile(), 'utf8'))

// By hand, for a run to wait at.
async function hold(t, name) {
  mkdirSync(at('state/taiyaku'), { recursive: true })
  const lock = await turnOn(at(`state/taiyaku/${name}.lock`))
  t.after(() => lock.isOpen && lock.close())
  return lock
}

const holdClaims = (t) => hold(t, 'try-apps')

const laneDir = (name = 'ios-lane') => at(`cache/taiyaku-try-app/lanes/${name}`)
const mainDir = () => at('cache/taiyaku-try-app/main')
const APP = 'dd/Build/Products/Release-iphoneos/Taiyaku.app'

const buildArgs = (dir, bundleId, ...more) => [
  ...['-project', 'clients/ios/Taiyaku.xcodeproj', '-scheme', 'Taiyaku', '-configuration', 'Release'],
  ...['-destination', 'generic/platform=iOS', '-derivedDataPath', join(dir, 'dd')],
  ...['-allowProvisioningUpdates', '-allowProvisioningDeviceRegistration'],
  ...['CODE_SIGN_STYLE=Automatic', 'DEVELOPMENT_TEAM=TEAM123456', `PRODUCT_BUNDLE_IDENTIFIER=${bundleId}`],
  ...more,
  'build',
]

// devicectl's words first, and then what to do about them.
const FAILED_INSTALL =
  /ERROR: install: The device is locked\.\n.*may be on the device all the same.*nothing was recorded.*run the same command again/

describe('a lane', { timeout: 120_000 }, () => {
  test('installs a lane as its own app', async () => {
    const head = git(root, 'rev-parse', 'HEAD')
    const out = await succeeds()
    const [build, ...otherBuilds] = builds()
    assert.deepEqual(otherBuilds, [])
    assert.equal(build.cwd, root)
    const settings = [
      'INFOPLIST_KEY_CFBundleDisplayName=Taiyaku Blue',
      'TAIYAKU_TRY_LANE=ios-lane',
      'TAIYAKU_TRY_ACCENT=#3e82d9',
      'TAIYAKU_TRY_READER_ACCENT=#84baff',
    ]
    assert.deepEqual(build.args, buildArgs(laneDir(), `${REGULAR}.blue`, ...settings))
    assert.equal(build.icon, BLUE_ICON)
    assert.match(readFileSync(join(laneDir(), 'build.log'), 'utf8'), /note: compiling/)

    assert.deepEqual(onDevice(), [`install ${REGULAR}.blue`])
    const install = ['devicectl', 'device', 'install', 'app', '--device', 'DEVICE-1', '--timeout', '600']
    assert.deepEqual(calls('xcrun')[0].args, [...install, join(laneDir(), APP)])
    const { installedAt, ...claim } = claims().blue
    assert.ok(Date.now() - new Date(installedAt) < 60_000, installedAt)
    const migrations = ['v1_initial', 'v2_more']
    assert.deepEqual(claim, { lane: 'ios-lane', worktree: root, commit: head, migrations })
    for (const shown of [`building ${head} as Taiyaku Blue`, 'Taiyaku Blue is', 'ios-lane', 'DEVICE-1', '2026-12-30']) {
      assert.ok(out.includes(shown), `${shown} in ${out}`)
    }
    assert.doesNotMatch(out, /uncommitted/)
  })

  test('takes a name, and builds what is not committed yet', async () => {
    await succeeds('--build-only')
    forget()
    appendFileSync(join(root, MIGRATIONS), '// changed\n')
    const out = await succeeds('Another one')
    assert.match(out, new RegExp(`${git(root, 'rev-parse', 'HEAD')}.*uncommitted`))
    assert.deepEqual(onDevice(), [`install ${REGULAR}.teal`])
    assert.ok(builds()[0].args.includes('TAIYAKU_TRY_LANE=another-one'))
  })

  test('asks for --fresh when a migration is gone', async () => {
    mkdirSync(at('elsewhere'))
    const teal = {
      ...{ lane: null, worktree: null, commit: 'abc', installedAt: '2026-12-20T12:00:00.000Z' },
      migrations: ['v1_initial', 'v2_more', 'v19_a'],
    }
    put(claimsFile(), JSON.stringify({ blue: { lane: 'other', worktree: at('elsewhere') }, teal }))
    deviceHas(REGULAR, `${REGULAR}.teal`)
    const out = await fails()
    assert.match(out, /Taiyaku Teal.*v19_a.*--fresh.*sources, sign-ins and downloads/s)
    assert.doesNotMatch(out, /v1_initial|v2_more/)
    assert.deepEqual(calls(), [])
    assert.deepEqual(claims().teal, { ...teal, lane: 'ios-lane', worktree: root })

    await succeeds('--fresh')
    const steps = ['info', 'uninstall', 'install']
    assert.deepEqual(onDevice(), steps.map((step) => `${step} ${REGULAR}.teal`))
    assert.deepEqual(claims().teal.migrations, ['v1_initial', 'v2_more'])
    await succeeds()
  })

  test('--fresh installs when there is no app to remove', async () => {
    deviceHas(REGULAR)
    order({ install: 'fail' })
    await fails('--fresh')
    order({})
    await succeeds('--fresh')
    const steps = ['info', 'install', 'info', 'install']
    assert.deepEqual(onDevice(), steps.map((step) => `${step} ${REGULAR}.blue`))
  })

  test('--fresh stops when it cannot tell whether there is an app to remove', async () => {
    deviceHas(`${REGULAR}.blue`)
    order({ info: 'fail' })
    assert.match(await fails('--fresh'), /ERROR: info: The device is locked\./)
    order({ result: {} })
    assert.match(await fails('--fresh'), /does not list the apps/)
    assert.deepEqual(onDevice(), Array(2).fill(`info ${REGULAR}.blue`))
  })

  test('stops when it finds no migrations', async () => {
    migrationsAre()
    assert.match(await fails(), /DatabaseManager\.swift/)
    assert.deepEqual(calls(), [])
  })

  test('installs nothing when the migrations change during the build', async () => {
    deviceHas(`${REGULAR}.blue`)
    order({ adds: 'v3_late' })
    assert.match(await fails('--fresh'), /migrations changed during the build/)
    assert.deepEqual(onDevice(), [])
    assert.equal(claims().blue.migrations, undefined)
    order({})
    await succeeds()
    assert.deepEqual(claims().blue.migrations, ['v1_initial', 'v2_more', 'v3_late'])
  })

  // The app can land although devicectl reports a failure, and the record is then the one before it.
  test('a failed install leaves the lane its colour and its record, and says to run it again', async () => {
    await succeeds()
    const before = claims()
    migrationsAre('v1_initial', 'v2_more', 'v3_new')
    const next = commit(root, 'Another migration')
    order({ install: 'fail' })
    assert.match(await fails(), FAILED_INSTALL)
    assert.deepEqual(claims(), before)
    order({})
    await succeeds()
    const { installedAt: _, ...claim } = claims().blue
    const migrations = ['v1_initial', 'v2_more', 'v3_new']
    assert.deepEqual(claim, { lane: 'ios-lane', worktree: root, commit: next, migrations })
  })

  test('installs nothing when the old app could not be removed', async () => {
    deviceHas(`${REGULAR}.blue`)
    order({ uninstall: 'fail' })
    assert.match(await fails('--fresh'), /ERROR: uninstall: The device is locked\./)
    assert.deepEqual(onDevice(), [`info ${REGULAR}.blue`, `uninstall ${REGULAR}.blue`])
  })

  test('puts the red icons back', async () => {
    await succeeds()
    assert.deepEqual(icons(), [BLUE_ICON, ''])

    forget()
    order({ build: 'fail' })
    const out = await fails()
    assert.equal(out.split("App.swift:3:1: error: cannot find 'x' in scope").length, 2, out)
    assert.ok(out.includes(join(laneDir(), 'build.log')), out)
    assert.doesNotMatch(out, /note: compiling/)
    assert.deepEqual(icons(), [BLUE_ICON, ''])

    forget()
    order({ build: 'wait' })
    const run = start()
    await until('building', () => builds().length === 1)
    // Sent over and over, because a later one must not end the script before the icons are back. None is
    // sent after that: node drops its handlers as it exits, and the signal would be what ends it.
    await until('stopped', () => icons().length === 2 || !run.child.kill('SIGTERM'))
    assert.equal((await endOf(run)).code, 1, run.out)
    assert.match(run.out, /stopped by SIGTERM/)
    assert.deepEqual(icons(), [BLUE_ICON, ''])
    assert.throws(() => process.kill(builds()[0].pid, 0), { code: 'ESRCH' })
    assert.deepEqual(onDevice(), [])
  })

  test('says so when the icons could not be put back', async () => {
    order({ build: 'fail', render: 'fail' })
    assert.match(await fails(), /cannot find 'x' in scope.*no renderer/s)
    order({ render: 'fail' })
    assert.match(await fails(), /no renderer/)
    assert.deepEqual(onDevice(), [])
  })

  test('builds again for a device the profile lacks', async () => {
    order({ devices: ['DEVICE-2'] })
    await succeeds()
    const destinations = builds().map(({ args }) => args[args.indexOf('-destination') + 1])
    assert.deepEqual(destinations, ['generic/platform=iOS', 'id=DEVICE-1'])
    assert.deepEqual(builds().map(({ icon }) => icon), [BLUE_ICON, BLUE_ICON])
    assert.deepEqual(icons(), [BLUE_ICON, ''])
    assert.deepEqual(onDevice(), [`install ${REGULAR}.blue`])
  })

  test('installs nothing when the profile lacks the device after a build for it too', async () => {
    order({ devices: ['DEVICE-2'], unregistered: true })
    assert.match(await fails(), /no profile that lists DEVICE-1.*try-app\.json/)
    assert.equal(builds().length, 2)
    assert.deepEqual(icons(), [BLUE_ICON, ''])
    assert.deepEqual(onDevice(), [])
  })

  test('only builds with --build-only', async () => {
    const out = await succeeds('--build-only', '--fresh')
    assert.ok(out.includes(`building ${git(root, 'rev-parse', 'HEAD')} as Taiyaku Blue`), out)
    assert.ok(out.endsWith(`\n${join(laneDir(), APP)}\n`), out)
    assert.deepEqual(onDevice(), [])
    assert.deepEqual(claims().blue, { lane: 'ios-lane', worktree: root })
  })

  // A build for the device can register it with the account, which is for an install to do.
  test('--build-only builds once, and says what the profile lacks', async () => {
    order({ devices: ['DEVICE-2'] })
    for (const [args, dir] of [[['--build-only'], laneDir()], [['--main', '--build-only'], mainDir()]]) {
      forget()
      const out = await succeeds(...args)
      assert.match(out, /the profile does not list DEVICE-1.*an install/)
      assert.ok(out.endsWith(`\n${join(dir, APP)}\n`), out)
      assert.equal(builds().length, 1)
    }
  })

  test('says whose colour it takes over', async () => {
    put(claimsFile(), JSON.stringify({ blue: { lane: 'earlier', worktree: at('gone') } }))
    assert.match(await succeeds('--build-only'), /taking over blue from "earlier"/)
    assert.doesNotMatch(await succeeds('--build-only'), /taking over/)
    await succeeds('--release')
    assert.doesNotMatch(await succeeds('other', '--build-only'), /taking over/)
  })

  // The icons and the generated project are the worktree's, whatever the runs are called.
  test('waits for another run in its worktree', async () => {
    order({ build: 'wait' })
    const first = start()
    await until('building', () => builds().length === 1)
    const second = start('other')
    await until('waiting', () => second.out.includes('waiting for another run'))
    assert.deepEqual(icons(), [BLUE_ICON])
    order({})
    for (const run of [first, second]) assert.equal((await endOf(run)).code, 0, run.out)
    assert.deepEqual(icons(), [BLUE_ICON, '', TEAL_ICON, ''])
    assert.deepEqual(builds().map(({ icon }) => icon), [BLUE_ICON, TEAL_ICON])
    assert.deepEqual(onDevice(), [`install ${REGULAR}.blue`, `install ${REGULAR}.teal`])
  })

  // The app can be on the device by then, and the next build has to be compared with this one.
  test('records an install that was under way when it was told to stop', async (t) => {
    order({ install: 'wait' })
    const run = start()
    await until('installing', () => onDevice().length === 1)
    const lock = await holdClaims(t)
    run.child.kill()
    await until('saying so', () => /stopped by SIGTERM.*ends after the install/.test(run.out))
    order({})
    await until('recording', () => run.out.includes('waiting for another lane'))
    lock.close()
    await run.ended
    assert.deepEqual(claims().blue.migrations, ['v1_initial', 'v2_more'], run.out)
  })

  test('names a program that is missing', async () => {
    for (const program of ['xcrun', 'xcodebuild', 'xcodegen', 'git']) {
      rmSync(at(`bin/${program}`))
      const out = await fails('ios-lane')
      assert.match(out, new RegExp(`${program} is not on PATH`))
      assert.doesNotMatch(out, /may be on the device/)
    }
  })
})

describe('the regular app', { timeout: 120_000 }, () => {
  const src = () => join(mainDir(), 'src')

  // From another clone, so that this one learns of it by fetching alone.
  function pushToMain(name) {
    git(scratch, 'clone', '--quiet', at('origin.git'), 'other')
    put(at(`other/${name}`), name)
    const pushed = commit(at('other'), name)
    git(at('other'), 'push', '--quiet', 'origin', 'main')
    return pushed
  }

  test('--main builds origin/main, whatever the worktree holds', async () => {
    const first = git(root, 'rev-parse', 'main')
    put(join(root, 'new.txt'), 'of the lane')
    const head = commit(root, 'Of the lane')
    migrationsAre('v1_initial', 'v2_more', 'v3_lane')

    for (const next of [() => first, () => pushToMain('next.txt')]) {
      forget()
      const expected = next()
      const out = await succeeds('--main')
      const [build, ...otherBuilds] = builds()
      assert.deepEqual(otherBuilds, [])
      assert.equal(build.cwd, src())
      assert.deepEqual(build.args, buildArgs(mainDir(), REGULAR))
      assert.equal(build.icon, '')
      assert.equal(git(src(), 'rev-parse', 'HEAD'), expected)
      assert.equal(existsSync(join(src(), 'new.txt')), false)
      assert.deepEqual(onDevice(), [`install ${REGULAR}`])
      assert.ok(out.includes(`building ${expected} as Taiyaku,`), out)
    }
    assert.equal(git(root, 'rev-parse', 'HEAD'), head)
    assert.equal(git(root, 'rev-parse', '--abbrev-ref', 'HEAD'), 'ios/Lane')
    assert.match(readFileSync(join(root, MIGRATIONS), 'utf8'), /v3_lane/)
    assert.equal(existsSync(claimsFile()), false)
  })

  const misled = {
    'a branch named origin/main': () => git(root, 'branch', 'origin/main', 'HEAD'),
    'a tag named origin/main': () => git(root, 'tag', 'origin/main', 'HEAD'),
    'a fetch setting that leaves main out': () =>
      git(root, 'config', 'remote.origin.fetch', '+refs/heads/other:refs/remotes/origin/other'),
  }
  for (const [what, mislead] of Object.entries(misled)) {
    test(`is built from the main of origin despite ${what}`, async () => {
      put(join(root, 'new.txt'), 'of the lane')
      commit(root, 'Of the lane')
      mislead()
      const expected = pushToMain('next.txt')
      const out = await succeeds('--main')
      assert.equal(git(src(), 'rev-parse', 'HEAD'), expected)
      assert.ok(out.includes(expected), out)
      assert.deepEqual(onDevice(), [`install ${REGULAR}`])
    })
  }

  test('says to run a failed install again, and does so', async () => {
    order({ install: 'fail' })
    assert.match(await fails('--main'), FAILED_INSTALL)
    assert.equal(existsSync(claimsFile()), false)
    order({})
    await succeeds('--main')
    assert.deepEqual(onDevice(), Array(2).fill(`install ${REGULAR}`))
  })

  test('is built by one run at a time, and holds up no lane', async () => {
    order({ build: 'wait' })
    const first = start('--main')
    await until('building main', () => builds().length === 1)
    const lane = start()
    await until('building the lane', () => builds().length === 2)
    const second = start('--main')
    await until('waiting', () => second.out.includes('waiting for another run'))
    assert.equal(builds().length, 2)
    order({})
    for (const run of [first, lane, second]) assert.equal((await endOf(run)).code, 0, run.out)
    assert.equal(builds().length, 3)
  })

  test('is built only from a checkout that nobody has changed', async () => {
    await succeeds('--main', '--build-only')
    assert.deepEqual(onDevice(), [])
    for (const path of ['new.swift', MIGRATIONS]) {
      forget()
      writeFileSync(join(src(), path), 'changed')
      const out = await fails('--main')
      assert.ok(out.includes(src()) && out.includes(path), out)
      assert.deepEqual(calls(), [])
      git(src(), 'stash', '--quiet', '--include-untracked')
    }
    // Removed by hand, it is still on git's list of worktrees.
    rmSync(src(), { recursive: true })
    await succeeds('--main')
  })

  test('is never uninstalled', async () => {
    assert.match(await fails('--main', '--fresh'), /--main does not go with --fresh/)
    assert.deepEqual(calls(), [])
    for (const path of [`${env.TRY_LOG}-git`, env.XDG_CACHE_HOME, env.XDG_STATE_HOME]) {
      assert.equal(existsSync(path), false, path)
    }

    const FLAGS = ['--main', '--fresh', '--build-only', '--release', '--status']
    for (let set = 0; set < 2 ** FLAGS.length; set++) {
      const flags = FLAGS.filter((_, i) => set & (2 ** i))
      const [first, ...others] = flags.filter((flag) => ['--main', '--release', '--status'].includes(flag))
      const goesWith = first === '--main' ? ['--main', '--build-only'] : [first]
      const isRefused = first !== undefined && (others.length > 0 || flags.some((flag) => !goesWith.includes(flag)))
      const before = calls().length
      const { out } = await endOf(start(...flags))
      assert.equal(out.includes('does not go with'), isRefused, `${flags}: ${out}`)
      if (isRefused) assert.equal(calls().length, before, String(flags))
    }
    assert.match(await fails('--main', 'ios-lane'), /--main does not go with a name/)
    const removed = onDevice().filter((call) => call.startsWith('uninstall'))
    assert.deepEqual([...new Set(removed)], [`uninstall ${REGULAR}.blue`])
  })

  test('is refused where devicectl is asked to uninstall', () => {
    const code = `
      const { uninstallApp } = await import(process.argv[1])
      const settings = { device: 'DEVICE-1', bundleId: '${REGULAR}' }
      await uninstallApp({ bundleId: process.argv[2], settings, dir: process.argv[3] })
    `
    const uninstall = (id) => {
      const args = ['--input-type=module', '-e', code, join(root, 'scripts/try-app.mjs'), id, scratch]
      execFileSync(process.execPath, args, { cwd: root, env, stdio: 'pipe' })
    }
    deviceHas(REGULAR, `${REGULAR}.blue`)
    assert.throws(() => uninstall(REGULAR), /never uninstalled/)
    assert.deepEqual(onDevice(), [])
    uninstall(`${REGULAR}.blue`)
    assert.deepEqual(onDevice(), [`info ${REGULAR}.blue`, `uninstall ${REGULAR}.blue`])
  })
})

describe('either app', { timeout: 120_000 }, () => {
  test("keeps the caller's settings out", async () => {
    const theirs = '#000000,#000000,#000000,#000000'
    env = { ...env, TAIYAKU_COMMIT: 'f'.repeat(40), TAIYAKU_TRY_LANE: 'theirs', TAIYAKU_TRY_ICON: theirs }
    await succeeds('--main')
    assert.notEqual(calls().length, 0)
    for (const { program, settings } of calls()) assert.deepEqual(settings, {}, program)

    forget()
    await succeeds()
    const given = calls().filter(({ settings }) => Object.keys(settings).length > 0)
    assert.deepEqual(given.map(({ program }) => program), ['xcodegen', 'render-app-icon.sh'])
    for (const { settings } of given) assert.deepEqual(settings, { TAIYAKU_TRY_ICON: BLUE_ICON })
  })

  test('is built from this repository, whatever git gets from the caller', async () => {
    const lane = commit(root, 'Of the lane', '--allow-empty')
    const main = git(root, 'rev-parse', 'main')
    git(scratch, 'clone', '--quiet', at('origin.git'), 'other')
    const other = commit(at('other'), 'Of the other', '--allow-empty')
    const clean = env
    const kept = { GIT_ASKPASS: 'askpass', GIT_SSH_COMMAND: 'ssh -v' }
    const listed = git(root, 'rev-parse', '--local-env-vars').split('\n')
    // Has git fetch from the other repository when it is asked for origin.
    const [key, value] = [`url.${at('other')}.insteadOf`, at('origin.git')]
    const counted = { GIT_CONFIG_COUNT: '1', GIT_CONFIG_KEY_0: key, GIT_CONFIG_VALUE_0: value }
    const misleading = [
      { GIT_DIR: at('other/.git') },
      // The lane's own, whose branch --main could move.
      { GIT_DIR: join(root, '.git') },
      counted,
      { GIT_CONFIG_PARAMETERS: `'${key}=${value}'` },
      { ...Object.fromEntries(listed.map((name) => [name, 'x'])), ...counted, GIT_CONFIG_KEY_12: 'x' },
    ]
    for (const given of misleading) {
      forget()
      env = { ...clean, ...kept, ...given }
      await succeeds()
      for (let i = 0; i < 2; i++) await succeeds('--main')
      env = clean
      const expected = ['GIT_ASKPASS', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_SSH_COMMAND']
      for (const call of calls()) assert.deepEqual(call.forGit, expected, call.program)
      assert.ok(builds()[0].args.includes('TAIYAKU_TRY_LANE=ios-lane'))
      assert.equal(claims().blue.commit, lane)
      assert.equal(git(join(mainDir(), 'src'), 'rev-parse', 'HEAD'), main)
      assert.equal(git(root, 'symbolic-ref', 'HEAD'), 'refs/heads/ios/Lane')
      assert.equal(git(root, 'rev-parse', 'HEAD'), lane)
      assert.equal(git(at('other'), 'symbolic-ref', 'HEAD'), 'refs/heads/main')
      assert.equal(git(at('other'), 'rev-parse', 'HEAD'), other)
    }
  })

  test('refuses a build that is not what was asked for', async () => {
    const other = '0'.repeat(40)
    const wrong = [
      [[], { plist: { CFBundleIdentifier: REGULAR } }],
      [[], { plist: { TaiyakuGitCommit: other } }],
      [[], { plist: { TaiyakuTryReaderAccent: '#ff9d88' } }],
      [[], { without: ['TaiyakuTryLane'] }],
      [[], { without: ['TaiyakuTryAccent'] }],
      [[], { without: ['CFBundleDisplayName'] }],
      [[], { plist: { CFBundleURLTypes: [{ CFBundleURLSchemes: ['taiyaku'] }] } }],
      [[], { plist: { TaiyakuAppStore: true } }],
      // The second build, for a device the profile lacks, is checked as the first is.
      [[], { devices: ['DEVICE-2'], again: { plist: { TaiyakuGitCommit: other } } }],
      [['--main'], { plist: { CFBundleIdentifier: `${REGULAR}.blue` } }],
      [['--main'], { plist: { TaiyakuGitCommit: other } }],
      [['--main'], { plist: { TaiyakuGitDirty: true } }],
      [['--main'], { plist: { TaiyakuAppStore: true } }],
      [['--main'], { plist: { TaiyakuTryLane: 'ios-lane' } }],
      [['--main'], { plist: { TaiyakuTryAccent: '#159084' } }],
      [['--main'], { plist: { TaiyakuTryReaderAccent: '#32ccb4' } }],
    ]
    for (const [args, orders] of wrong) {
      order(orders)
      const { plist, without = Object.keys(plist) } = orders.again ?? orders
      assert.match(await fails(...args), new RegExp(`not what was asked for.*${without[0]} is`, 's'))
    }
    assert.deepEqual(onDevice(), [])
  })
})

describe('the device', { timeout: 120_000 }, () => {
  const WAITING = 'waiting for another run to finish with DEVICE-1'

  test('is left to one run, from before the uninstall until the install is recorded', async (t) => {
    git(root, 'worktree', 'add', '--quiet', '--detach', at('elsewhere'))
    deviceHas(`${REGULAR}.blue`)
    order({ info: 'wait' })
    const first = start('--fresh')
    await until('asking the device', () => onDevice().length === 1)
    const others = [startIn(at('elsewhere'), 'other'), start('--main')]
    for (const run of others) await until('waiting', () => run.out.includes(WAITING))
    const claimsLock = await holdClaims(t)
    order({})
    await until('recording', () => first.out.includes('waiting for another lane'))
    // Longer than a run that waits takes to ask again.
    await sleep(500)
    assert.deepEqual(onDevice(), ['info', 'uninstall', 'install'].map((step) => `${step} ${REGULAR}.blue`))
    claimsLock.close()
    for (const run of [first, ...others]) assert.equal((await endOf(run)).code, 0, run.out)
    assert.deepEqual(onDevice().slice(3).sort(), [`install ${REGULAR}`, `install ${REGULAR}.teal`])
  })

  test('is not waited for once the run is told to stop', async (t) => {
    await hold(t, 'try-device-DEVICE-1')
    for (const args of [['--fresh'], ['--main']]) {
      const run = start(...args)
      await until('waiting', () => run.out.includes(WAITING))
      run.child.kill()
      assert.equal((await endOf(run)).code, 1, run.out)
      assert.match(run.out, /try-app: stopped by SIGTERM/)
    }
    assert.deepEqual(onDevice(), [])
    assert.equal(claims().blue.migrations, undefined)
  })
})

describe('the colours', { timeout: 120_000 }, () => {
  test("--release frees the colour and removes only the lane's directory", async () => {
    await succeeds()
    await succeeds('other')
    forget()
    const { blue, teal } = claims()
    const out = await succeeds('--release')
    assert.equal(out, 'blue is free. Taiyaku Blue stays on the device until the next lane takes blue.\n')
    assert.deepEqual(claims(), { blue: { ...blue, lane: null, worktree: null }, teal })
    assert.equal(existsSync(laneDir()), false)
    assert.equal(existsSync(join(laneDir('other'), APP)), true)
    assert.deepEqual(calls(), [])

    assert.match(await fails('ios-lane', '--release'), /"ios-lane" has no try colour.*nothing to remove/)
    assert.equal(existsSync(laneDir()), false)
  })

  test('--release does not say that a lane with no recorded install has an app on the device', async () => {
    await succeeds('--build-only')
    const unsure = 'Taiyaku Blue, if it is on the device, stays there until the next lane takes blue.'
    assert.equal(await succeeds('--release'), `blue is free. ${unsure}\n`)
  })

  test("--release waits for the lane's build, wherever it is called", async () => {
    git(root, 'worktree', 'add', '--quiet', '--detach', at('elsewhere'))
    order({ build: 'wait' })
    const build = start()
    await until('building', () => builds().length === 1)
    const release = startIn(at('elsewhere'), 'ios-lane', '--release')
    await until('waiting', () => release.out.includes('waiting for another run'))
    assert.equal(existsSync(laneDir()), true)
    order({})
    for (const run of [build, release]) assert.equal((await endOf(run)).code, 0, run.out)
    assert.equal(existsSync(laneDir()), false)
    assert.equal(claims().blue.lane, null)
  })

  test('--release removes what a lane left that has lost its colour', async () => {
    await succeeds()
    const others = { blue: { ...claims().blue, lane: 'other' } }
    writeFileSync(claimsFile(), JSON.stringify(others))
    put(join(laneDir('other'), 'build.log'), '')
    const out = await succeeds('--release')
    assert.match(out, /"ios-lane" had no try colour/)
    assert.ok(out.includes(laneDir()), out)
    assert.equal(existsSync(laneDir()), false)
    assert.equal(existsSync(laneDir('other')), true)
    assert.deepEqual(claims(), others)
  })

  test('--release changes nothing when the lane has moved in the meantime', async (t) => {
    const moved = { blue: { lane: 'ios-lane', worktree: at('elsewhere') } }
    for (const before of [{}, { blue: { lane: 'ios-lane', worktree: root } }]) {
      put(claimsFile(), JSON.stringify(before))
      put(join(laneDir(), 'build.log'), '')
      const lock = await holdClaims(t)
      const release = start('--release')
      await until('waiting', () => release.out.includes('waiting for another lane'))
      put(claimsFile(), JSON.stringify(moved))
      lock.close()
      assert.equal((await endOf(release)).code, 1, release.out)
      assert.match(release.out, /"ios-lane" has moved to another worktree; run this again/)
      assert.equal(existsSync(join(laneDir(), 'build.log')), true)
      assert.deepEqual(claims(), moved)
    }
  })

  test('--release frees the colour of a worktree that is gone', async () => {
    put(claimsFile(), JSON.stringify({ blue: { lane: 'ios-lane', worktree: at('gone') } }))
    put(join(laneDir(), 'build.log'), '')
    await succeeds('--release')
    assert.equal(claims().blue.lane, null)
    assert.equal(existsSync(laneDir()), false)
    assert.equal(existsSync(at('gone')), false)
  })

  test('--release says so when the worktree it waits for is removed', async (t) => {
    const worktree = at('elsewhere')
    mkdirSync(join(worktree, 'clients/ios/.build'), { recursive: true })
    const lock = await turnOn(join(worktree, 'clients/ios/.build/try-app.lock'))
    t.after(() => lock.isOpen && lock.close())
    const before = { blue: { lane: 'ios-lane', worktree } }
    put(claimsFile(), JSON.stringify(before))
    put(join(laneDir(), 'build.log'), '')
    const release = start('--release')
    await until('waiting', () => release.out.includes('waiting for another run'))
    rmSync(worktree, { recursive: true })
    assert.equal((await endOf(release)).code, 1, release.out)
    assert.ok(release.out.endsWith(`\ntry-app: ${worktree} was removed while this waited for it; run this again\n`), release.out)
    assert.deepEqual(claims(), before)
    assert.equal(existsSync(join(laneDir(), 'build.log')), true)
    await succeeds('--release')
    assert.equal(claims().blue.lane, null)
  })

  test('changes nothing when it is told to stop while another lane has the claims', async (t) => {
    const lock = await holdClaims(t)
    const stopsWaiting = async (...args) => {
      const run = start(...args)
      await until('waiting', () => run.out.includes('waiting for another lane'))
      run.child.kill()
      await until('stopped', () => run.child.exitCode !== null)
      assert.equal((await endOf(run)).code, 1)
      assert.match(run.out, /try-app: stopped by SIGTERM/)
    }
    await stopsWaiting()
    assert.equal(existsSync(claimsFile()), false)
    lock.close()

    await succeeds()
    const before = claims()
    await holdClaims(t)
    await stopsWaiting('--release')
    assert.deepEqual(claims(), before)
    assert.equal(existsSync(join(laneDir(), APP)), true)
  })

  // Another worktree, on a later commit, can have more colours, and shares the claims.
  test('names a colour that this checkout does not know, and leaves it alone', async () => {
    const pink = { lane: 'ios-lane', worktree: at('elsewhere'), commit: 'a'.repeat(40), later: true }
    pink.installedAt = '2026-12-20T12:00:00.000Z'
    mkdirSync(pink.worktree)
    put(claimsFile(), JSON.stringify({ pink }))
    put(join(laneDir(), 'build.log'), '')
    for (const args of [['--release'], []]) {
      const run = start(...args)
      await until('ended', () => run.child.exitCode !== null)
      assert.match(run.out, /"ios-lane" has pink in .*this checkout does not know/)
      assert.ok(run.out.includes(pink.worktree), run.out)
    }
    assert.deepEqual(calls(), [])
    assert.equal(existsSync(join(laneDir(), 'build.log')), true)

    await succeeds('other')
    const [blue, last, ...rest] = (await succeeds('--status')).trim().split('\n')
    assert.match(blue, /^blue +other +/)
    assert.match(last, /^pink +ios-lane +a{12} +installed 2026-12-20 .*not a colour of this checkout/)
    assert.deepEqual(rest, [])
    rmSync(pink.worktree, { recursive: true })
    const gone = (await succeeds('--status')).trim().split('\n').at(-1)
    assert.match(gone, /^pink .*worktree is gone.*not a colour of this checkout/)
    assert.doesNotMatch(gone, /free to take/)
    await succeeds('other', '--release')
    assert.deepEqual(claims().pink, pink)
  })

  test('--status prints the colours in use', async () => {
    assert.match(await succeeds('--status'), /no try colour is in use/)
    await succeeds('--build-only')
    assert.match(await succeeds('--status'), /^blue +ios-lane +not installed yet\n$/)
    await succeeds()
    await succeeds('other')
    const { blue, teal } = claims()
    blue.installedAt = '2026-12-20T12:00:00.000Z'
    teal.worktree = at('gone')
    writeFileSync(claimsFile(), JSON.stringify({ blue, teal }))
    const head = git(root, 'rev-parse', 'HEAD').slice(0, 12)
    const lines = (await succeeds('--status')).trim().split('\n')
    assert.equal(lines.length, 2)
    assert.match(lines[0], new RegExp(`^blue +ios-lane +${head} +installed 2026-12-20$`))
    assert.match(lines[1], new RegExp(`^teal +other +${head} +installed .*worktree is gone`))
    await succeeds('--release')
    assert.doesNotMatch(await succeeds('--status'), /blue/)
  })
})
