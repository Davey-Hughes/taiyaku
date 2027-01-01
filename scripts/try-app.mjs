#!/usr/bin/env node
// Installs this worktree's build on a device as an app of its own, in a colour of its own, or main as
// the regular app.
//
//   scripts/try-app.mjs [name] [--main] [--fresh] [--build-only] [--status] [--release]
//
// The spec 2026-12-23-try-apps-design.md says why it is built as it is.
import { closeSync, existsSync, mkdirSync, openSync, readFileSync, rmSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { parseArgs } from 'node:util'
import {
  COLOURS,
  claimColour,
  holdDevice,
  readClaims,
  readSettings,
  recordInstall,
  releaseColour,
  worktreeOf,
} from './try-app-claims.mjs'
import { nameFrom, run, turnOn, withoutSettings } from './try-server.mjs'

const ROOT = join(import.meta.dirname, '..')
const USAGE = 'usage: scripts/try-app.mjs [name] [--main] [--fresh] [--build-only] [--status] [--release]'
const RENDERER = 'clients/ios/scripts/render-app-icon.sh'
const MIGRATIONS = 'clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift'
const APP = 'dd/Build/Products/Release-iphoneos/Taiyaku.app'

// What each of these may come with. The others go together.
const GOES_WITH = { '--main': ['--build-only'], '--release': ['a name'], '--status': [] }

const cacheDir = () => resolve(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'taiyaku-try-app')
const laneDir = (lane) => join(cacheDir(), 'lanes', lane)

// No colour is the regular app, here and in what builds and installs.
const titleOf = (colour) => (colour ? `Taiyaku ${colour.name[0].toUpperCase()}${colour.name.slice(1)}` : 'Taiyaku')

// Swedish writes a day as YYYY-MM-DD.
const dayOf = (time) => new Date(time).toLocaleDateString('sv')

// What `git rev-parse --local-env-vars` lists, and the settings that GIT_CONFIG_COUNT counts: each can lead
// git to a repository of the caller's, whatever directory it runs in. GIT_SSH_COMMAND, GIT_ASKPASS and the
// like are not among them, but sign-in settings passed through GIT_CONFIG_COUNT or `git -c` are stripped
// too, because any setting passed that way can point git at another repository.
const GIT_LOCAL = [
  /^GIT_(DIR|COMMON_DIR|WORK_TREE|IMPLICIT_WORK_TREE|INDEX_FILE|PREFIX|SHALLOW_FILE|GRAFT_FILE)$/,
  /^GIT_(OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|NO_REPLACE_OBJECTS|REPLACE_REF_BASE)$/,
  /^GIT_CONFIG(_PARAMETERS|_COUNT|_KEY_\d+|_VALUE_\d+)?$/,
]

// Without the caller's TAIYAKU_* variables too: TAIYAKU_COMMIT would put another commit's name on the
// build, and the TAIYAKU_TRY_* settings would make a try app of the regular one.
const environment = () =>
  Object.fromEntries(
    Object.entries(withoutSettings()).filter(([name]) => !GIT_LOCAL.some((pattern) => pattern.test(name))),
  )

async function call(command, args, { signal, env, ...options } = {}) {
  try {
    return await run(command, args, { signal, env: { ...environment(), ...env }, ...options })
  } catch (error) {
    // A program that was stopped has not failed.
    signal?.throwIfAborted()
    if (error.code === 'ENOENT') throw new Error(`${command} is not on PATH`)
    throw error
  }
}

const git = async (cwd, args, signal) => (await call('git', args, { cwd, signal })).trimEnd()

// Holds `file` for one run until the lock is closed.
function holdLock(file, stop) {
  mkdirSync(dirname(file), { recursive: true })
  return turnOn(file, stop, `waiting for another run to finish, which holds ${file}`)
}

// One for every lane a worktree builds, because they share its icons and its generated project.
const holdWorktree = (worktree, stop) => holdLock(join(worktree, 'clients/ios/.build/try-app.lock'), stop)

function migrationsIn(root) {
  const file = join(root, MIGRATIONS)
  const found = readFileSync(file, 'utf8').matchAll(/registerMigration\("([^"]+)"/g)
  const names = Array.from(found, ([, name]) => name)
  if (names.length === 0) throw new Error(`${file} has no registerMigration("…")`)
  return names
}

// The build settings, and what the built Info.plist has to say.
function plan({ settings, lane, colour, commit }) {
  const bundleId = colour === null ? settings.bundleId : `${settings.bundleId}.${colour.name}`
  const buildSettings = [
    'CODE_SIGN_STYLE=Automatic',
    `DEVELOPMENT_TEAM=${settings.team}`,
    `PRODUCT_BUNDLE_IDENTIFIER=${bundleId}`,
  ]
  const wanted = {
    CFBundleIdentifier: bundleId,
    TaiyakuGitCommit: commit,
    TaiyakuTryLane: lane,
    TaiyakuTryAccent: colour?.accent,
    TaiyakuTryReaderAccent: colour?.readerAccent,
    // The App Store version locks reading, and comes from the App Store alone.
    TaiyakuAppStore: undefined,
  }
  if (colour === null) {
    wanted.TaiyakuGitDirty = false
  } else {
    buildSettings.push(
      `INFOPLIST_KEY_CFBundleDisplayName=${titleOf(colour)}`,
      `TAIYAKU_TRY_LANE=${lane}`,
      `TAIYAKU_TRY_ACCENT=${colour.accent}`,
      `TAIYAKU_TRY_READER_ACCENT=${colour.readerAccent}`,
    )
    wanted.CFBundleDisplayName = titleOf(colour)
    // Claimed by both apps, a link could open either.
    wanted.CFBundleURLTypes = undefined
  }
  return { bundleId, buildSettings, wanted }
}

async function xcodebuild({ root, dir, destination, buildSettings, stop }) {
  const log = join(dir, 'build.log')
  const args = [
    ...['-project', 'clients/ios/Taiyaku.xcodeproj', '-scheme', 'Taiyaku', '-configuration', 'Release'],
    ...['-destination', destination, '-derivedDataPath', join(dir, 'dd')],
    ...['-allowProvisioningUpdates', '-allowProvisioningDeviceRegistration'],
    ...buildSettings,
    'build',
  ]
  const output = openSync(log, 'w')
  try {
    await call('xcodebuild', args, { cwd: root, output, signal: stop })
  } catch (error) {
    // Without a cause it did not run, or was stopped.
    if (error.cause === undefined) throw error
    const errors = readFileSync(log, 'utf8').split('\n').filter((line) => line.includes('error:'))
    // Xcode repeats some of them at the end.
    throw new Error([`the build failed (${error.cause}); its log is ${log}`, ...new Set(errors)].join('\n'))
  } finally {
    closeSync(output)
  }
}

const shown = (value) => (value === undefined ? 'missing' : JSON.stringify(value))

async function readInfo(app, wanted, stop) {
  const args = ['-convert', 'json', '-o', '-', join(app, 'Info.plist')]
  const info = JSON.parse(await call('plutil', args, { signal: stop }))
  const wrong = Object.keys(wanted)
    .filter((key) => info[key] !== wanted[key])
    .map((key) => `${key} is ${shown(info[key])}, and should be ${shown(wanted[key])}`)
  if (wrong.length > 0) throw new Error(['the build is not what was asked for:', ...wrong].join('\n  '))
  return info
}

async function readProfile(app, stop) {
  const profile = join(app, 'embedded.mobileprovision')
  const text = await call('security', ['cms', '-D', '-i', profile], { signal: stop })
  const ends = /<key>ExpirationDate<\/key>\s*<date>([^<]+)<\/date>/.exec(text)?.[1]
  const devices = /<key>ProvisionedDevices<\/key>\s*<array>([^]*?)<\/array>/.exec(text)?.[1] ?? ''
  if (ends === undefined) throw new Error(`${profile} does not say when it ends`)
  return { ends, lists: (device) => devices.includes(`<string>${device}</string>`) }
}

// Builds `root` into `dir`. An app that is not what was asked for is an error.
async function build({ root, dir, settings, lane, colour = null, commit, buildOnly, stop }) {
  const { bundleId, buildSettings, wanted } = plan({ settings, lane, colour, commit })
  const { device } = settings
  const title = titleOf(colour)
  const app = join(dir, APP)
  const buildFor = async (destination) => {
    await xcodebuild({ root, dir, destination, buildSettings, stop })
    return { info: await readInfo(app, wanted, stop), profile: await readProfile(app, stop) }
  }
  // Puts the red icons back however this function ends, because the worktree's next build may be a regular
  // one. No sooner, because a second build takes the icons from there again. Without `stop`, or a signal
  // would leave them in the lane's colour.
  await using _icons = colour && {
    [Symbol.asyncDispose]: () => call(join(root, RENDERER), [], { cwd: root }),
  }
  const env = colour === null ? {} : { TAIYAKU_TRY_ICON: colour.icon.join() }
  const spec = ['generate', '--spec', 'clients/ios/project.yml']
  await call('xcodegen', spec, { cwd: root, env, signal: stop })
  console.log(`building ${commit} as ${title}, which takes some minutes`)
  let built = await buildFor('generic/platform=iOS')
  const lacksDevice = () => !built.profile.lists(device)
  if (lacksDevice() && buildOnly) {
    // A build for the device can register it with the account.
    console.log(`the profile does not list ${device}; an install builds once more, to add it`)
  } else if (lacksDevice()) {
    console.log(`the profile does not list ${device}; building once more, for that device`)
    built = await buildFor(`id=${device}`)
    if (lacksDevice()) {
      const advice = 'check that "device" in try-app.json is its UDID, and that Xcode can reach it'
      throw new Error(`Xcode made no profile that lists ${device}, so nothing is installed; ${advice}`)
    }
  }
  return { app, bundleId, title, isDirty: built.info.TaiyakuGitDirty, ends: built.profile.ends }
}

// Ten minutes in seconds, after which devicectl gives up: a device that stops answering would hold up every
// other run.
const DEVICECTL_LIMIT = '600'

const devicectl = (command, { device }, args, stop) => {
  const options = ['--device', device, '--timeout', DEVICECTL_LIMIT]
  return call('xcrun', ['devicectl', 'device', ...command, ...options, ...args], { signal: stop })
}

async function isOnDevice({ bundleId, settings, dir, stop }) {
  const file = join(dir, 'apps.json')
  // Lists this app alone, or none.
  await devicectl(['info', 'apps'], settings, ['--bundle-id', bundleId, '--json-output', file], stop)
  const apps = JSON.parse(readFileSync(file, 'utf8')).result?.apps
  if (!Array.isArray(apps)) {
    throw new Error(`${file}, from devicectl, does not list the apps on ${settings.device}`)
  }
  return apps.length > 0
}

// Refused here, where no caller gets past it: the regular app holds its owner's library.
export async function uninstallApp({ bundleId, settings, dir, stop }) {
  if (bundleId === settings.bundleId) throw new Error(`${bundleId} is the regular app, never uninstalled`)
  if (await isOnDevice({ bundleId, settings, dir, stop })) {
    await devicectl(['uninstall', 'app'], settings, [bundleId], stop)
  }
}

async function installApp({ app, title, settings, stop }) {
  stop.throwIfAborted()
  console.log(`installing ${title} on ${settings.device}`)
  const tell = () => console.log(`${stop.reason.message}, but this run ends after the install`)
  stop.addEventListener('abort', tell)
  try {
    // Without `stop`: the device may finish what devicectl began, and the install would go unrecorded.
    await devicectl(['install', 'app'], settings, [app])
  } catch (error) {
    // Without a cause it did not run.
    if (error.cause === undefined) throw error
    const landed = `${title} may be on the device all the same, but nothing was recorded`
    throw new Error(`${error.message}\n${landed}; run the same command again`)
  } finally {
    stop.removeEventListener('abort', tell)
  }
}

const report = ({ title, from, commit, isDirty = false, device, ends }) => `
${title} is installed.
  Built from:  ${from}
  Commit:      ${commit}${isDirty ? ', with uncommitted changes' : ''}
  Device:      ${device}
  Profile:     ends on ${dayOf(ends)}
`

async function tryLane({ lane, isFresh, buildOnly, stop }) {
  const settings = readSettings()
  const { device } = settings
  const dir = laneDir(lane)
  using _turn = await holdWorktree(ROOT, stop)
  const colour = await claimColour({ lane, worktree: ROOT, limit: settings.tryApps, signal: stop })
  const migrations = migrationsIn(ROOT)
  // Of the colour, not the lane: the app that is on the device may be an earlier lane's.
  const { migrations: installed = [] } = readClaims()[colour.name]
  const gone = installed.filter((name) => !migrations.includes(name))
  if (gone.length > 0 && !isFresh) {
    const title = titleOf(colour)
    throw new Error(
      `the database of ${title} on the device has had migrations this build lacks: ${gone.join(', ')}\n` +
        `--fresh removes ${title} first, with its sources, sign-ins and downloads, never the regular app's`,
    )
  }
  const commit = await git(ROOT, ['rev-parse', 'HEAD'], stop)
  mkdirSync(dir, { recursive: true })
  const built = await build({ root: ROOT, dir, settings, lane, colour, commit, buildOnly, stop })
  if (buildOnly) return console.log(built.app)
  // The app can hold either set, and the next build would be compared with the wrong one.
  if (migrationsIn(ROOT).join() !== migrations.join()) {
    throw new Error('the migrations changed during the build, so nothing is installed; run this again')
  }
  using _device = await holdDevice(device, stop)
  if (isFresh) await uninstallApp({ ...built, settings, dir, stop })
  await installApp({ ...built, settings, stop })
  await recordInstall({ colour: colour.name, commit, migrations })
  console.log(report({ ...built, from: lane, commit, device }))
}

// In full: git takes a tag or a local branch named origin/main before the remote's.
const MAIN = 'refs/remotes/origin/main'

// Resolves with a checkout of origin's main in `dir`, and its commit.
async function checkOutMain(dir, stop) {
  const root = join(dir, 'src')
  // Named on both sides, because the clone's own fetch setting can leave main out.
  await git(ROOT, ['fetch', 'origin', `+refs/heads/main:${MAIN}`], stop)
  const commit = await git(ROOT, ['rev-parse', MAIN], stop)
  if (!existsSync(root)) {
    // Forced, because git still lists a worktree whose directory was removed by hand.
    await git(ROOT, ['worktree', 'add', '--force', '--detach', root, commit], stop)
    return { root, commit }
  }
  const changed = await git(root, ['status', '--porcelain', '--untracked-files=normal'], stop)
  if (changed !== '') {
    throw new Error(`the regular app is built from main alone, and ${root} has changed files:\n${changed}`)
  }
  await git(root, ['checkout', '--detach', commit], stop)
  return { root, commit }
}

async function installMain({ buildOnly, stop }) {
  const settings = readSettings()
  const { device } = settings
  const dir = join(cacheDir(), 'main')
  using _turn = await holdLock(join(dir, 'lock'), stop)
  const { root, commit } = await checkOutMain(dir, stop)
  const built = await build({ root, dir, settings, commit, buildOnly, stop })
  if (buildOnly) return console.log(built.app)
  using _device = await holdDevice(device, stop)
  await installApp({ ...built, settings, stop })
  console.log(report({ ...built, from: 'main', commit, device }))
}

function printStatus() {
  const claims = readClaims()
  const known = COLOURS.map(({ name }) => name)
  const inUse = [...new Set([...known, ...Object.keys(claims)])].filter((name) => claims[name]?.lane)
  if (inUse.length === 0) return console.log('no try colour is in use')
  const widest = (texts) => Math.max(...texts.map((text) => text.length))
  const names = widest(inUse)
  const lanes = widest(inUse.map((name) => claims[name].lane))
  for (const name of inUse) {
    const { lane, worktree, commit, installedAt } = claims[name]
    const installed = commit ? `${commit.slice(0, 12)}  installed ${dayOf(installedAt)}` : 'not installed yet'
    const isKnown = known.includes(name)
    // Only a colour of this checkout can be given out here.
    const gone = existsSync(worktree) ? '' : `  (${isKnown ? 'free to take: ' : ''}its worktree is gone)`
    const unknown = isKnown ? '' : '  (not a colour of this checkout)'
    console.log(`${name.padEnd(names)}  ${lane.padEnd(lanes)}  ${installed}${gone}${unknown}`)
  }
}

async function release(lane, stop) {
  const dir = laneDir(lane)
  let isRemoved = false
  let isRecorded = false
  const clean = () => {
    // Read here, under the claims lock, before another lane can have the colour.
    isRecorded = Object.values(readClaims()).some((claim) => claim?.lane === lane && claim.commit)
    isRemoved = existsSync(dir)
    rmSync(dir, { recursive: true, force: true })
  }
  const from = worktreeOf(lane)
  // The lane's worktree, which need not be this one: a build there would lose its directory. One that is
  // gone builds nothing.
  const hold = () =>
    holdWorktree(from, stop).catch((error) => {
      if (stop.aborted || existsSync(from)) throw error
      throw new Error(`${from} was removed while this waited for it; run this again`)
    })
  using _turn = from !== undefined && existsSync(from) ? await hold() : null
  const colour = await releaseColour(lane, { from, clean, signal: stop })
  if (colour === null) {
    if (!isRemoved) throw new Error(`"${lane}" has no try colour, and there is nothing to remove in ${dir}`)
    // Another lane took the colour over when this one's worktree was gone.
    return console.log(`"${lane}" had no try colour. Removed what it had left in ${dir}.`)
  }
  const { name } = colour
  // A failed install can have put the app there and left no record.
  const stays = isRecorded ? ' stays on the device' : ', if it is on the device, stays there'
  console.log(`${name} is free. ${titleOf(colour)}${stays} until the next lane takes ${name}.`)
}

async function tryApp(argv, stop) {
  const boolean = { type: 'boolean' }
  const { values, positionals } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: { main: boolean, fresh: boolean, 'build-only': boolean, status: boolean, release: boolean },
  })
  if (positionals.length > 1) throw new Error(`one name at most\n${USAGE}`)
  const given = [...Object.keys(values).map((flag) => `--${flag}`), ...positionals.map(() => 'a name')]
  for (const [flag, others] of Object.entries(GOES_WITH)) {
    const wrong = given.find((it) => it !== flag && !others.includes(it))
    if (given.includes(flag) && wrong) throw new Error(`${flag} does not go with ${wrong}\n${USAGE}`)
  }
  const { main: isMain, fresh: isFresh, 'build-only': buildOnly } = values
  if (values.status) return printStatus()
  if (isMain) return installMain({ buildOnly, stop })
  const lane = nameFrom(positionals[0] ?? (await git(ROOT, ['rev-parse', '--abbrev-ref', 'HEAD'], stop)), USAGE)
  if (values.release) return release(lane, stop)
  await tryLane({ lane, isFresh, buildOnly, stop })
}

// What went wrong, and then what went wrong while that was being undone.
function messagesOf(error) {
  if (error instanceof SuppressedError) return [...messagesOf(error.suppressed), ...messagesOf(error.error)]
  // Of a wait that a signal ended, whose own message does not say so.
  if (error.name === 'AbortError') return messagesOf(error.cause)
  return [error.message]
}

async function main(argv) {
  const stopping = new AbortController()
  // They stay on: a second signal must not end the script before the icons are red again.
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => stopping.abort(new Error(`stopped by ${signal}`)))
  }
  // Writing to a terminal or pipe that has closed is no reason to end.
  for (const stream of [process.stdout, process.stderr]) stream.on('error', () => {})
  try {
    await tryApp(argv, stopping.signal)
  } catch (error) {
    for (const message of messagesOf(error)) console.error(`try-app: ${message}`)
    process.exitCode = 1
  }
}

if (import.meta.main) await main(process.argv.slice(2))
