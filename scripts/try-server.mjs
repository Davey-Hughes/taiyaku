#!/usr/bin/env node
// Serves this worktree's branch on a copy of a library, for someone to try.
//
//   scripts/try-server.mjs [name] [--db FILE] [--fresh] [--login] [-- <serve flags>]
//
// web/README.md, "Trying a branch on a server", is the guide, and
// docs/superpowers/specs/2026-12-21-try-server-design.md says why it is built as it is.
import { spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { once } from 'node:events'
import {
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { copyFile, cp, mkdir, rename, rm } from 'node:fs/promises'
import { connect } from 'node:net'
import { homedir } from 'node:os'
import { join, resolve } from 'node:path'
import { createInterface } from 'node:readline'
import { text } from 'node:stream/consumers'
import { setTimeout as sleep } from 'node:timers/promises'
import { parseArgs } from 'node:util'
import { hostsFor, signer, startProxy } from './try-proxy.mjs'

const ROOT = join(import.meta.dirname, '..')
const USAGE = 'usage: scripts/try-server.mjs [name] [--db FILE] [--fresh] [--login] [-- <serve flags>]'
const PASSWORD = 'pw'
const FIRST_PORT = 4500
const PORTS = 400
const TAILSCALE_TIMEOUT = 20_000
// `serve` gives itself under ten seconds to stop.
const SERVE_TIMEOUT = 15_000

export function nameFrom(branch, usage = USAGE) {
  const name = branch.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '')
  if (branch === 'HEAD' || name === '') throw new Error(`"${branch}" names no branch; give a name\n${usage}`)
  return name
}

export const firstPort = (name) =>
  FIRST_PORT + (createHash('sha256').update(name).digest().readUInt32BE() % PORTS)

const targetOf = (port) => `http://127.0.0.1:${port}`

// `own` is the port this name's killed run left on the tailnet, or null. The entry alone does not say
// whose it is: anybody's `tailscale serve --bg --https=4700 4700` makes the same one.
const isFree = (port, { published, own }) =>
  !published.has(port) || (port === own && published.get(port) === targetOf(port))

export function choosePort(name, { listening, published, own = null }) {
  for (let i = 0; i < PORTS; i++) {
    const port = FIRST_PORT + ((firstPort(name) - FIRST_PORT + i) % PORTS)
    if (isFree(port, { published, own }) && !listening.has(port)) return port
  }
  throw new Error(`every port from ${FIRST_PORT} to ${FIRST_PORT + PORTS - 1} is taken`)
}

// The library has a directory of its own, because `taiyaku` keeps its backups and covers beside it.
const copyIn = (dir) => join(dir, 'library', 'library.db')

// `prepare` gets the new copy's path before the copy is kept. One it does not finish is never served.
export async function prepareCopy({ source, dir, fresh, prepare = async () => {} }) {
  const kept = join(dir, 'library')
  if (!fresh && existsSync(kept)) return false
  const taken = join(dir, 'library.new')
  await rm(taken, { recursive: true, force: true })
  await mkdir(taken, { recursive: true })
  const copy = join(taken, 'library.db')
  await copyFile(source, copy)
  await copyFile(`${source}-wal`, `${copy}-wal`).catch((error) => {
    if (error.code !== 'ENOENT') throw error
  })
  const covers = `${source}.custom-covers`
  // Never copied as a link: the try server would add and delete covers in the real directory.
  if (existsSync(covers)) await cp(covers, `${copy}.custom-covers`, { recursive: true, dereference: true })
  await prepare(copy)
  await rm(kept, { recursive: true, force: true })
  await rename(taken, kept)
  return true
}

const recordOf = (dir) => join(dir, 'running.json')

// Renamed into place, so another start never reads half of it.
function record(dir, url) {
  writeFileSync(`${recordOf(dir)}.new`, JSON.stringify({ pid: process.pid, url }))
  renameSync(`${recordOf(dir)}.new`, recordOf(dir))
}

export function runningAs(dir) {
  if (!existsSync(recordOf(dir))) return null
  const run = JSON.parse(readFileSync(recordOf(dir), 'utf8'))
  try {
    process.kill(run.pid, 0)
  } catch {
    return null
  }
  return run
}

// Holds `file` until the lock is closed, or resolves with null when another run has it or asks for it at
// the same moment. The lock is SQLite's because the system drops that when a process ends in any way, and
// never gives it to two starts. A file with a pid in it promises neither.
async function lockOn(file) {
  const { DatabaseSync } = await import('node:sqlite')
  const lock = new DatabaseSync(file)
  try {
    lock.exec('BEGIN EXCLUSIVE')
    return lock
  } catch (error) {
    lock.close()
    if (error.errstr !== 'database is locked') throw error
    return null
  }
}

// Holds `dir` for one run of its name.
export async function claim(dir) {
  mkdirSync(dir, { recursive: true })
  const lock = await lockOn(join(dir, 'lock'))
  if (lock !== null) return lock
  const run = runningAs(dir)
  if (run === null) throw new Error(`another run is starting or stopping in ${dir}`)
  const state = run.url === null ? 'still starting' : `already running at ${run.url}`
  throw new Error(`this name is ${state} (pid ${run.pid})`)
}

// Varied, or two runs that got in each other's way would do so again.
const aMoment = (signal) => sleep(50 + Math.random() * 200, undefined, { signal })

// Waits until no other run holds `file`, and holds it.
export async function turnOn(file, signal, waiting = 'waiting for another start to build this worktree') {
  for (let isFirst = true; ; isFirst = false) {
    const lock = await lockOn(file)
    if (lock !== null) return lock
    if (isFirst) console.log(waiting)
    await aMoment(signal)
  }
}

// What `taiyaku` runs with: a try server's settings come from its command line alone. With the caller's
// TAIYAKU_STUMP_URL and its key, it would write beside the real archives as it starts.
export const withoutSettings = () =>
  Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('TAIYAKU_')))

// Resolves with what a program printed, unless `output` sends that elsewhere: 'inherit', or an open file.
// A program is started in a process group of its own, here and in `launch`: Ctrl-C reaches a whole group,
// and this script has to choose what stops when.
export async function run(command, args, { input = '', output = 'pipe', cwd = ROOT, signal, env } = {}) {
  signal?.throwIfAborted()
  const child = spawn(command, args, { cwd, detached: true, stdio: ['pipe', output, output], env })
  // The group, because a build is stopped with the compilers it started.
  const kill = () => {
    try {
      process.kill(-child.pid)
    } catch (error) {
      if (error.code !== 'ESRCH') throw error
    }
  }
  signal?.addEventListener('abort', kill)
  // A program may end without reading its input.
  child.stdin.on('error', () => {})
  child.stdin.end(input)
  try {
    const printed = output === 'pipe' ? [text(child.stdout), text(child.stderr)] : ['', '']
    const [[code, killed], stdout, stderr] = await Promise.all([once(child, 'close'), ...printed])
    if (code === 0) return stdout
    const cause = code ?? killed
    throw new Error(`${command} ${args.join(' ')} failed (${cause}): ${(stdout + stderr).trim()}`, { cause })
  } finally {
    signal?.removeEventListener('abort', kill)
  }
}

function orStop(promise, stop) {
  const stopped = Promise.withResolvers()
  const end = () => stopped.reject(stop.reason)
  if (stop.aborted) end()
  stop.addEventListener('abort', end)
  return Promise.race([promise, stopped.promise]).finally(() => stop.removeEventListener('abort', end))
}

const WASM = 'crates/taiyaku-wasm/pkg'

// Everything the browser's module is built from, with the time each last changed. That is `ctime`,
// because a program that puts a file in place can set its `mtime` back.
function wasmSources(root) {
  const inCrates = ['crates/taiyaku-core', 'crates/taiyaku-wasm'].flatMap((crate) =>
    readdirSync(join(root, crate), { recursive: true }).map((path) => join(crate, path)),
  )
  return ['Cargo.lock', 'Cargo.toml', ...inCrates]
    .filter((path) => !path.startsWith(WASM))
    .map((path) => `${path} ${lstatSync(join(root, path)).ctimeMs}`)
    .join('\n')
}

// Builds the browser's module, unless it is one built from these sources.
export async function buildWasm(root, signal) {
  // Read before the build, so a change made while it runs is built by the next start.
  const sources = wasmSources(root)
  // In `pkg`, which the build empties first: one that was cut short leaves none, whoever ran it.
  const builtFrom = join(root, WASM, '.built-from')
  if (existsSync(builtFrom) && readFileSync(builtFrom, 'utf8') === sources) return
  // Asked first, because the build empties `pkg` before it needs it.
  await run('wasm-pack', ['--version'], { signal }).catch((error) => {
    if (error.code !== 'ENOENT') throw error
    throw new Error("the browser's WASM module has to be built, and wasm-pack is not installed")
  })
  await run(join(root, 'scripts/build-wasm.sh'), [], { output: 'inherit', signal })
  writeFileSync(builtFrom, sources)
}

// Builds this worktree into `dir` and resolves with the server's path there.
async function buildBranch({ name, dir, stop }) {
  if (!existsSync(join(ROOT, 'web/node_modules'))) {
    throw new Error('web/node_modules is missing; run pnpm -C web install --frozen-lockfile')
  }
  // Until the web build is done, because it reads the module another start would empty and build again.
  using _turn = await turnOn(join(ROOT, 'web/node_modules/.try-server-lock'), stop)
  await buildWasm(ROOT, stop)
  await run('cargo', ['build', '--release', '-p', 'taiyaku-cli'], { output: 'inherit', signal: stop })
  const metadata = await run('cargo', ['metadata', '--format-version', '1', '--no-deps'], { signal: stop })
  // A copy, because the next build would replace the one that is running.
  const binary = join(dir, 'taiyaku')
  await copyFile(join(JSON.parse(metadata).target_directory, 'release', 'taiyaku'), binary)
  // Both have to be set when Vite loads.
  process.env.NODE_ENV = 'production'
  process.env.VITE_TAIYAKU_TRY = name
  const { buildRenderer } = await import('../web/scripts/build-renderer.mjs')
  // `serve` looks for the renderer beside the web build, under this name.
  // Vite lists every file it writes, several hundred lines that would bury the address.
  const quiet = { logLevel: 'warn' }
  await orStop(buildRenderer(join(dir, 'dist'), join(dir, 'dist-renderer'), quiet), stop)
  return binary
}

async function withLibrary(copy, use) {
  const { DatabaseSync } = await import('node:sqlite')
  const db = new DatabaseSync(copy)
  try {
    return use(db)
  } finally {
    db.close()
  }
}

async function adminOf(copy) {
  const find = "SELECT name FROM user WHERE role = 'admin' ORDER BY id LIMIT 1"
  const admin = await withLibrary(copy, (db) => db.prepare(find).get())
  if (admin === undefined) throw new Error('the library has no administrator to sign in as')
  return admin.name
}

// Sets the password, and keeps the server from scanning the real directories, putting documents in them
// and writing into the archives. web/README.md names what can still change the real files.
async function makeSafe(copy, binary, stop) {
  const args = ['library', 'user', 'password', await adminOf(copy), '--db', copy]
  // First, because it migrates the copy, and an old library lacks these columns before that.
  const input = `${PASSWORD}\n${PASSWORD}\n`
  await run(binary, args, { input, signal: stop, env: withoutSettings() })
  const pause = "UPDATE root SET paused_at = COALESCE(paused_at, datetime('now')), keeps_documents = 0"
  await withLibrary(copy, (db) => db.exec(`${pause}; UPDATE user SET can_stamp = 0`))
}

// A run ended by SIGKILL leaves its server on the copy, and `serve` counts on being alone on its library.
async function refuseSecondServer(copy) {
  const processes = await run('ps', ['-A', '-ww', '-o', 'pid=', '-o', 'args='])
  const servers = processes.split('\n').filter((line) => line.includes(` serve --db ${copy} `))
  if (servers.length === 0) return
  const pids = servers.map((line) => Number.parseInt(line, 10)).join(' ')
  throw new Error(`an earlier run left its server on this copy; stop it first: kill ${pids}`)
}

function launch(binary, args) {
  const stdio = ['ignore', 'ignore', 'pipe']
  const child = spawn(binary, args, { detached: true, stdio, env: withoutSettings() })
  const ended = once(child, 'exit').then(([code, killed]) => code ?? killed)
  const listening = Promise.withResolvers()
  let before = []
  const lines = createInterface({ input: child.stderr })
  lines.on('line', (line) => {
    if (before === null) return console.error(line)
    before.push(line)
    const port = /^taiyaku serve listening on http:\/\/.*:(\d+)$/.exec(line)?.[1]
    if (port === undefined) return
    console.error(before.join('\n'))
    before = null
    listening.resolve(Number(port))
  })
  lines.on('close', () => {
    const advice = 'If a newer branch has changed this copy, --fresh takes a new one.'
    const failed = (code) =>
      new Error(`the server ended (${code}) before it listened, and said:\n${before?.join('\n')}\n${advice}`)
    ended.then((code) => listening.reject(failed(code)), listening.reject)
  })
  async function end() {
    child.kill()
    const late = setTimeout(() => child.kill('SIGKILL'), SERVE_TIMEOUT)
    await ended.finally(() => clearTimeout(late))
  }
  return { listening: listening.promise, ended, end }
}

const tailscale = (...args) => run('tailscale', args, { signal: AbortSignal.timeout(TAILSCALE_TIMEOUT) })

// Each published port and where it leads: undefined when that is more or other than one proxy.
async function publishedPorts() {
  const config = JSON.parse(await tailscale('serve', 'status', '--json'))
  const { TCP = {}, Web = {}, Foreground = {} } = config ?? {}
  // `TCP` has every port, and `Web` says where one leads unless it is a raw TCP forward.
  const ports = new Map(Object.keys(TCP).map((port) => [Number(port), undefined]))
  for (const [host, { Handlers: handlers }] of Object.entries(Web)) {
    const target = Object.keys(handlers).length === 1 ? handlers['/']?.Proxy : undefined
    ports.set(Number(host.slice(host.lastIndexOf(':') + 1)), target)
  }
  // Each `tailscale serve` that still runs in a terminal has a config of its own.
  for (const { TCP: open = {} } of Object.values(Foreground)) {
    for (const port of Object.keys(open)) ports.set(Number(port), undefined)
  }
  return ports
}

async function readTailnet() {
  const { BackendState: state, Self: self } = JSON.parse(await tailscale('status', '--json'))
  if (state !== 'Running') throw new Error(`tailscale is ${state}`)
  return { host: self.DNSName.replace(/\.$/, ''), published: await publishedPorts() }
}

// Tailscale refuses a change to its entries when another program made one at the same moment.
const isConflict = (error) => error.message.includes('etag mismatch')

async function untilAccepted(change) {
  for (let left = 10; ; left--) {
    try {
      return await change()
    } catch (error) {
      if (left === 0 || !isConflict(error)) throw error
    }
    await aMoment()
  }
}

// The port this name has on the tailnet, or may have, for the run after one that was killed. Written after
// publishing and removed before unpublishing, or a run killed in between would claim an entry somebody
// else makes later. It outlives an entry taken off by hand, so what is at the port may not be this name's.
const ownPortIn = (dir) => join(dir, 'published')

function ownPort(dir) {
  return existsSync(ownPortIn(dir)) ? Number(readFileSync(ownPortIn(dir), 'utf8')) : null
}

// The entry is read again before each try of both: the change that got in between can be to this port.
// `publish` resolves with null, or with why its call failed when the port can be on the tailnet anyway:
// after any failure but a conflict, which is sure to have changed nothing.
const publish = (port, own) =>
  untilAccepted(async () => {
    const published = await publishedPorts()
    if (!isFree(port, { published, own })) throw new Error(`somebody else has just published port ${port}`)
    try {
      await tailscale('serve', '--bg', `--https=${port}`, targetOf(port))
      return null
    } catch (error) {
      if (isConflict(error)) throw error
      return `${error.message}\n  If port ${port} is on the tailnet anyway, stopping tries to take it off.`
    }
  })

async function unpublish(dir, port) {
  const off = ['serve', `--https=${port}`, 'off']
  const isOn = async () => (await publishedPorts()).get(port) === targetOf(port)
  // When publishing failed, the file can hold another port, which a killed run left.
  if (ownPort(dir) === port) rmSync(ownPortIn(dir))
  try {
    await untilAccepted(async () => {
      if (await isOn()) await tailscale(...off)
    })
  } catch (error) {
    // The call can fail after it took the port off.
    if (!(await isOn().catch(() => true))) return
    writeFileSync(ownPortIn(dir), String(port))
    const advice = `run tailscale ${off.join(' ')}`
    throw new Error(`port ${port} may still be on the tailnet; ${advice}\n${error.message}`)
  }
}

async function answersOnIPv6(port) {
  const socket = connect(port, '::1')
  try {
    await once(socket, 'connect')
    return true
  } catch {
    return false
  } finally {
    socket.destroy()
  }
}

async function openProxy(name, { published, own, host, ...rest }) {
  const listening = new Set()
  for (;;) {
    const port = choosePort(name, { listening, published, own })
    try {
      // A browser can take `localhost` for `::1`, and would reach a program that listens there alone.
      if (!(await answersOnIPv6(port))) {
        return { port, proxy: await startProxy({ port, hosts: hostsFor(port, host), ...rest }) }
      }
    } catch (error) {
      if (error.code !== 'EADDRINUSE') throw error
    }
    listening.add(port)
  }
}

async function checkSignIn(signIn, admin) {
  try {
    await signIn()
  } catch (error) {
    if (error.status === undefined) throw error
    const advice = '--fresh takes a new copy, with the password set again'
    throw new Error(`${error.message} for ${admin} with the password ${PASSWORD}; ${advice}`)
  }
}

async function optionsFrom(argv) {
  const cut = argv.includes('--') ? argv.indexOf('--') : argv.length
  const { values, positionals } = parseArgs({
    args: argv.slice(0, cut),
    allowPositionals: true,
    options: { db: { type: 'string' }, fresh: { type: 'boolean' }, login: { type: 'boolean' } },
  })
  if (positionals.length > 1) throw new Error(`one name at most\n${USAGE}`)
  const db = values.db ?? process.env.TAIYAKU_TRY_DB
  if (!db) throw new Error('name the library to copy, with --db FILE or in TAIYAKU_TRY_DB')
  const source = resolve(db)
  if (!existsSync(source)) throw new Error(`there is no library at ${source}`)
  const branch = positionals[0] ?? (await run('git', ['rev-parse', '--abbrev-ref', 'HEAD'])).trim()
  const { fresh = false, login = false } = values
  // The `-wal` and the covers are beside the real file, not beside a link to it.
  return { name: nameFrom(branch), source: realpathSync(source), fresh, login, flags: argv.slice(cut + 1) }
}

// Serves until `stop` aborts or the server ends. Whatever it starts puts its undoing in `undo`.
async function serveBranch(argv, { build, stop, undo }) {
  const { name, source, fresh, login, flags } = await optionsFrom(argv)
  const dir = resolve(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'taiyaku-try', name)
  const copy = copyIn(dir)

  const lock = await claim(dir)
  undo.push(() => lock.close())
  await refuseSecondServer(copy)
  record(dir, null)
  undo.push(() => rmSync(recordOf(dir), { force: true }))

  const binary = await orStop(build({ name, dir, stop }), stop)
  const prepare = (taken) => makeSafe(taken, binary, stop)
  const isNew = await prepareCopy({ source, dir, fresh, prepare })
  const admin = await adminOf(copy)
  stop.throwIfAborted()

  const loopback = ['--addr', '127.0.0.1:0', '--trusted-proxy', '127.0.0.1', '--insecure-cookies']
  const files = ['--db', copy, '--cache', join(dir, 'cache'), '--web', join(dir, 'dist')]
  // `serve` reads the first of a repeated flag, so none of `flags` can point it at the real library.
  const server = launch(binary, ['serve', ...files, ...loopback, ...flags])
  undo.push(server.end)
  const upstream = await orStop(server.listening, stop)

  let tailnet = { host: null, published: new Map() }
  let missing = null
  try {
    tailnet = await readTailnet()
  } catch (error) {
    missing = error.message
  }
  const signIn = login ? null : signer({ upstream, name: admin, password: PASSWORD })
  const own = ownPort(dir)
  const { port, proxy } = await openProxy(name, { ...tailnet, own, upstream, signIn })
  undo.push(() => {
    proxy.close()
    proxy.closeAllConnections()
  })
  if (!login) await checkSignIn(signIn, admin)
  stop.throwIfAborted()

  if (missing === null) {
    if (own !== port && tailnet.published.get(own) === targetOf(own)) {
      // Not taken off, because somebody else can have made this entry since.
      const advice = `if a killed run left it there, run tailscale serve --https=${own} off`
      console.error(`try-server: port ${own} is on the tailnet; ${advice}`)
    }
    try {
      missing = await publish(port, own)
      // Before the proxy closes: until then no other run can take the port and publish it again.
      undo.push(() => unpublish(dir, port))
    } catch (error) {
      missing = error.message
    }
  }
  if (missing === null) writeFileSync(ownPortIn(dir), String(port))
  stop.throwIfAborted()

  const here = `http://localhost:${port}/`
  const origin = isNew ? 'a new copy' : 'the copy of an earlier run; --fresh takes a new one'
  const url = missing === null ? `https://${tailnet.host}:${port}/` : here
  record(dir, url)
  console.log(`
${name} is ready.
  Tailnet:       ${missing === null ? url : `none, because ${missing}`}
  This machine:  ${here}
  Account:       ${admin}, password ${PASSWORD}${login ? '' : ' (already signed in)'}
  Directory:     ${dir} (${origin})
  Stop it with Ctrl-C or: kill ${process.pid}
`)
  throw new Error(`the server ended by itself (${await orStop(server.ended, stop)})`)
}

export async function main(argv, { build = buildBranch } = {}) {
  const stopping = new AbortController()
  // They stay on: a second signal must not end the script before everything is undone.
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, () => stopping.abort())
  process.on('uncaughtException', (error) => stopping.abort(error))
  // Writing to a terminal or pipe that has closed is no reason to end.
  for (const stream of [process.stdout, process.stderr]) stream.on('error', () => {})

  const stop = stopping.signal
  const undo = []
  const failures = []
  try {
    await serveBranch(argv, { build, stop, undo })
  } catch (error) {
    const why = stop.aborted ? stop.reason : error
    if (why.name !== 'AbortError') failures.push(why)
  }
  for (const step of undo.toReversed()) {
    try {
      await step()
    } catch (error) {
      failures.push(error)
    }
  }
  for (const { message } of failures) console.error(`try-server: ${message}`)
  // Not left to end by itself: a web build that was stopped still runs in this process.
  process.exit(failures.length === 0 ? 0 : 1)
}

if (import.meta.main) await main(process.argv.slice(2))
