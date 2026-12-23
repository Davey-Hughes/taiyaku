// Tests for scripts/try-server.mjs, run as `node --test` (node's own runner, no install).
// The whole command runs in a process of its own, on stand-ins for the build, `taiyaku` and `tailscale`:
// what it leaves behind when it ends depends on real signals and real processes.
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import {
  existsSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs'
import { mkdir, mkdtemp, rm, utimes, writeFile } from 'node:fs/promises'
import { createServer, get } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { after, afterEach, before, beforeEach, describe, test } from 'node:test'
import { setTimeout as sleep } from 'node:timers/promises'
import { pathToFileURL } from 'node:url'
import {
  buildWasm,
  choosePort,
  claim,
  firstPort,
  nameFrom,
  prepareCopy,
  runningAs,
  turnOn,
} from './try-server.mjs'

const SCRIPT = pathToFileURL(join(import.meta.dirname, 'try-server.mjs')).href

let scratch

beforeEach(async () => {
  scratch = await mkdtemp(join(tmpdir(), 'try-server-'))
})

afterEach(() => rm(scratch, { recursive: true, force: true }))

test('names a server after its branch', () => {
  assert.equal(nameFrom('library-groups-web'), 'library-groups-web')
  assert.equal(nameFrom('Fix/O768 extras'), 'fix-o768-extras')
  assert.equal(nameFrom('--x--'), 'x')
  for (const none of ['HEAD', '', '..']) assert.throws(() => nameFrom(none), /give a name/)
  assert.throws(() => nameFrom('HEAD', 'usage: another'), /give a name\nusage: another$/)
})

describe('the port', () => {
  test('gives a name the same port each time', () => {
    // The first four bytes of the name's SHA-256, as sha256sum prints them.
    assert.equal(firstPort('library-groups-web'), 4500 + (0x7e809dd9 % 400))
    assert.equal(firstPort('try-one'), 4500 + (0x024592ce % 400))
    const ports = Array.from({ length: 2000 }, (_, i) => firstPort(`branch-${i}`))
    assert.equal(Math.min(...ports), 4500)
    assert.equal(Math.max(...ports), 4899)
  })

  test('passes over a port something else has', () => {
    const first = firstPort('try-one')
    const own = `http://127.0.0.1:${first}`
    const choose = (listening, published, own) =>
      choosePort('try-one', { listening: new Set(listening), published: new Map(published), own })
    assert.equal(choose([], []), first)
    assert.equal(choose([first], []), first + 1)
    assert.equal(choose([], [[first, 'http://127.0.0.1:3000']]), first + 1)
    assert.equal(choose([], [[first, undefined]]), first + 1)
    // Leading to itself, it can be what a killed run left or somebody's server that is down.
    assert.equal(choose([], [[first, own]]), first + 1)
    assert.equal(choose([], [[first, own]], first + 1), first + 1)
    assert.equal(choose([], [[first, own]], first), first)
    assert.equal(choose([first], [[first, own]], first), first + 1)
    assert.equal(choose([], [[first, 'http://127.0.0.1:3000']], first), first + 1)
  })

  test('goes from the last port back to the first, and says when all are taken', () => {
    const all = Array.from({ length: 400 }, (_, i) => 4500 + i)
    const none = { published: new Map() }
    const upTo = (end) => new Set(all.filter((port) => port >= firstPort('try-one') || port < end))
    assert.equal(choosePort('try-one', { listening: upTo(4500), ...none }), 4500)
    assert.equal(choosePort('try-one', { listening: upTo(4502), ...none }), 4502)
    assert.throws(() => choosePort('try-one', { listening: new Set(all), ...none }), /4500 to 4899/)
  })
})

describe('the copy', () => {
  let source
  let dir
  let copy

  beforeEach(async () => {
    source = join(scratch, 'source', 'library.db')
    dir = join(scratch, 'try-one')
    copy = join(dir, 'library', 'library.db')
    await mkdir(join(scratch, 'source'))
    await writeFile(source, 'the library')
    await utimes(source, 1000, 1000)
  })

  test('copies the library without opening it', async () => {
    assert.equal(await prepareCopy({ source, dir, fresh: false }), true)
    assert.equal(readFileSync(copy, 'utf8'), 'the library')
    assert.deepEqual(readdirSync(join(dir, 'library')), ['library.db'])
    assert.deepEqual(readdirSync(join(scratch, 'source')), ['library.db'])

    writeFileSync(copy, 'tried')
    writeFileSync(`${copy}-wal`, 'old')
    writeFileSync(`${copy}-shm`, 'old')
    assert.equal(await prepareCopy({ source, dir, fresh: false }), false)
    assert.equal(readFileSync(copy, 'utf8'), 'tried')
    assert.equal(readFileSync(`${copy}-wal`, 'utf8'), 'old')

    assert.equal(await prepareCopy({ source, dir, fresh: true }), true)
    assert.equal(readFileSync(copy, 'utf8'), 'the library')
    assert.deepEqual(readdirSync(join(dir, 'library')), ['library.db'])

    writeFileSync(`${source}-wal`, 'not yet in the library')
    assert.equal(await prepareCopy({ source, dir, fresh: true }), true)
    assert.equal(readFileSync(`${copy}-wal`, 'utf8'), 'not yet in the library')

    assert.equal(readFileSync(source, 'utf8'), 'the library')
    assert.equal(statSync(source).mtimeMs, 1_000_000)
  })

  test('takes the custom covers along, and only reads them', async () => {
    const covers = `${source}.custom-covers`
    const copied = `${copy}.custom-covers`
    const seen = []
    const prepare = async (path) => seen.push(readdirSync(`${path}.custom-covers`))
    await mkdir(covers)
    writeFileSync(join(covers, 'first'), 'a cover')
    await prepareCopy({ source, dir, fresh: false, prepare })
    assert.equal(readFileSync(join(copied, 'first'), 'utf8'), 'a cover')

    writeFileSync(join(copied, 'tried'), 'another')
    await prepareCopy({ source, dir, fresh: true, prepare })
    assert.deepEqual(readdirSync(copied), ['first'])
    assert.deepEqual(seen, [['first'], ['first']])

    // Copied as a link, the directory would be the library's own.
    const elsewhere = join(scratch, 'elsewhere')
    renameSync(covers, elsewhere)
    symlinkSync(elsewhere, covers)
    await prepareCopy({ source, dir, fresh: true })
    writeFileSync(join(copied, 'tried'), 'another')
    assert.deepEqual(readdirSync(copied), ['first', 'tried'])
    assert.deepEqual(readdirSync(elsewhere), ['first'])
  })

  test('takes a copy again when the last one was not made ready', async () => {
    const prepare = async (path) => {
      writeFileSync(path, 'half ready')
      writeFileSync(`${path}-wal`, 'half ready')
      throw new Error('no pause')
    }
    await assert.rejects(prepareCopy({ source, dir, fresh: false, prepare }), /no pause/)
    const seen = []
    const ready = async (path) => seen.push(readFileSync(path, 'utf8'), existsSync(`${path}-wal`))
    assert.equal(await prepareCopy({ source, dir, fresh: false, prepare: ready }), true)
    assert.deepEqual(seen, ['the library', false])
    assert.equal(await prepareCopy({ source, dir, fresh: false, prepare }), false)

    // A new copy that fails leaves the one it was to replace.
    writeFileSync(copy, 'tried')
    await assert.rejects(prepareCopy({ source, dir, fresh: true, prepare }), /no pause/)
    assert.equal(readFileSync(copy, 'utf8'), 'tried')
  })
})

describe('one run for each name', () => {
  const record = (pid, url) => writeFileSync(join(scratch, 'running.json'), JSON.stringify({ pid, url }))

  async function deadPid() {
    const child = spawn(process.execPath, ['-e', ''])
    await once(child, 'exit')
    return child.pid
  }

  test('says when the name is already running', async () => {
    assert.equal(runningAs(scratch), null)
    record(process.pid, 'https://desk.example:4500/')
    assert.deepEqual(runningAs(scratch), { pid: process.pid, url: 'https://desk.example:4500/' })
    record(await deadPid(), 'https://desk.example:4500/')
    assert.equal(runningAs(scratch), null)
  })

  test('lets one of two starts have the directory', async () => {
    const dir = join(scratch, 'new')
    const starts = await Promise.allSettled([claim(dir), claim(dir)])
    const won = starts.filter(({ status }) => status === 'fulfilled')
    const lost = starts.filter(({ status }) => status === 'rejected')
    assert.deepEqual([won.length, lost.length], [1, 1])
    assert.match(lost[0].reason.message, /starting or stopping/)
    won[0].value.close()
    ;(await claim(dir)).close()
  })

  test('is not stopped by what a killed run left', async () => {
    const hold = `
      const { claim } = await import(process.argv[1])
      const lock = await claim(process.argv[2])
      console.log('held')
      setInterval(() => lock.isOpen, 1000)
    `
    const child = spawn(process.execPath, ['--input-type=module', '-e', hold, SCRIPT, scratch])
    await once(child.stdout, 'data')
    record(child.pid, 'https://desk.example:4500/')
    await assert.rejects(claim(scratch), new RegExp(`running at https://desk.example:4500/ .*${child.pid}`))
    record(child.pid, null)
    await assert.rejects(claim(scratch), new RegExp(`still starting.*${child.pid}`))
    child.kill('SIGKILL')
    await once(child, 'exit')
    // The system may have given the dead run's pid to another program.
    record(process.pid, 'https://desk.example:4500/')
    ;(await claim(scratch)).close()
  })
})

describe("the browser's module", () => {
  const core = 'crates/taiyaku-core/src/lib.rs'
  const at = (path) => join(scratch, path)
  const put = (path, text) => writeFileSync(at(path), text)
  const built = () => readFileSync(at('crates/taiyaku-wasm/pkg/module.js'), 'utf8')
  const builds = () => readFileSync(at('builds'), 'utf8').length

  // Empties `pkg` and fills it again, as the real one does. `cut` ends it in between, and `edit` is a
  // change made to the source once the build has read it.
  const BUILD = `#!${process.execPath}
const { appendFileSync, existsSync, mkdirSync, readFileSync } = require('node:fs')
const { renameSync, rmSync, writeFileSync } = require('node:fs')
process.chdir(require('node:path').join(__dirname, '..'))
const pkg = 'crates/taiyaku-wasm/pkg'
rmSync(pkg, { recursive: true, force: true })
mkdirSync(pkg)
appendFileSync('builds', '.')
if (existsSync('cut')) process.kill(process.pid, 'SIGKILL')
writeFileSync(pkg + '/module.js', readFileSync('${core}'))
if (existsSync('edit')) renameSync('edit', '${core}')
`

  const { PATH } = process.env

  beforeEach(async () => {
    for (const path of ['crates/taiyaku-core/src', 'crates/taiyaku-wasm/src', 'scripts', 'bin']) {
      await mkdir(at(path), { recursive: true })
    }
    for (const path of ['Cargo.lock', 'Cargo.toml', 'crates/taiyaku-wasm/src/lib.rs']) put(path, '')
    put(core, 'first')
    await writeFile(at('scripts/build-wasm.sh'), BUILD, { mode: 0o755 })
    await writeFile(at('bin/wasm-pack'), `#!${process.execPath}\n`, { mode: 0o755 })
    process.env.PATH = at('bin')
  })

  afterEach(() => {
    process.env.PATH = PATH
  })

  test('is built when a source has changed, and only then', async () => {
    await buildWasm(scratch)
    await buildWasm(scratch)
    assert.deepEqual([builds(), built()], [1, 'first'])

    const changes = {
      'a source': () => put(core, 'second'),
      'the lock file': () => put('Cargo.lock', 'new'),
      'the binding': () => put('crates/taiyaku-wasm/src/lib.rs', 'new'),
      'a new file': () => put('crates/taiyaku-core/src/new.rs', ''),
      'a file gone': () => rmSync(at('crates/taiyaku-core/src/new.rs')),
      'a source given an old time': () => utimes(at(core), 1000, 1000),
      'a source changed with that time put back': async () => {
        put(core, 'third')
        await utimes(at(core), 1000, 1000)
      },
    }
    let expected = 1
    for (const [what, change] of Object.entries(changes)) {
      await change()
      await buildWasm(scratch)
      await buildWasm(scratch)
      assert.equal(builds(), ++expected, what)
    }
    assert.equal(built(), 'third')
  })

  test('is built again after a build that was cut short', async () => {
    put('cut', '')
    await assert.rejects(buildWasm(scratch), /SIGKILL/)
    rmSync(at('cut'))
    await buildWasm(scratch)
    assert.deepEqual([builds(), built()], [2, 'first'])

    // By hand, over a module that was whole.
    put('cut', '')
    await once(spawn(at('scripts/build-wasm.sh')), 'exit')
    rmSync(at('cut'))
    await buildWasm(scratch)
    assert.deepEqual([builds(), built()], [4, 'first'])
  })

  test('is built again for a change made during the build', async () => {
    put('edit', 'second')
    await buildWasm(scratch)
    assert.equal(built(), 'first')
    await buildWasm(scratch)
    assert.equal(built(), 'second')
  })

  test('says that wasm-pack is missing, and leaves the module there is', async () => {
    await buildWasm(scratch)
    rmSync(at('bin/wasm-pack'))
    await buildWasm(scratch)
    put(core, 'second')
    await assert.rejects(buildWasm(scratch), /wasm-pack is not installed/)
    assert.equal(built(), 'first')
  })

  test('is built and read by one start at a time', { timeout: 20_000 }, async (t) => {
    const { mock } = t.mock.method(console, 'log', () => {})
    const turn = await turnOn(at('lock'))
    const leaving = new AbortController()
    const left = turnOn(at('lock'), leaving.signal)
    let isNext = false
    const next = turnOn(at('lock')).then((lock) => {
      isNext = true
      return lock
    })
    await sleep(500)
    leaving.abort()
    await assert.rejects(left, { name: 'AbortError' })
    assert.equal(isNext, false)
    turn.close()
    ;(await next).close()
    // Each says once that it waits.
    assert.equal(mock.callCount(), 2)
  })
})

// Migrates, checks passwords and signs in as `taiyaku` does, on a library of two tables.
const TAIYAKU = `#!${process.execPath}
const { appendFileSync, existsSync, readFileSync } = require('node:fs')
const { createServer } = require('node:http')
const { DatabaseSync } = require('node:sqlite')
const args = process.argv.slice(2)
const flag = (name) => args[args.indexOf(name) + 1]
const end = (why) => { console.error(why); process.exit(3) }
appendFileSync(process.env.TRY_LOG, args.join(' ') + '\\n')
const settings = Object.keys(process.env).filter((name) => name.startsWith('TAIYAKU_'))
appendFileSync(process.env.TRY_LOG + '-settings', args[0] + ':' + settings + '\\n')
if (existsSync(process.env.TRY_BREAK + '-' + args[0])) end('cannot read this library')
const db = new DatabaseSync(flag('--db'))
if (args[0] === 'library') {
  const [first, second] = readFileSync(0, 'utf8').split('\\n')
  if (first !== second) end('the two passwords did not match')
  db.exec('ALTER TABLE root ADD COLUMN paused_at TEXT')
  db.prepare('UPDATE user SET password = ? WHERE name = ?').run(first, args[3])
} else {
  db.prepare('SELECT paused_at FROM root').all()
  const server = createServer(async (req, res) => {
    if (req.url === '/end') process.exit(4)
    if (req.method === 'POST') {
      let body = ''
      for await (const part of req) body += part
      const { name, password } = JSON.parse(body)
      const known = db.prepare('SELECT 1 FROM user WHERE name = ? AND password = ?').get(name, password)
      if (known) res.setHeader('Set-Cookie', 'taiyaku_session=' + name)
      return res.writeHead(known ? 204 : 401).end()
    }
    res.writeHead(req.headers.cookie ? 200 : 401).end(req.headers.cookie)
  })
  server.listen(0, '127.0.0.1', () => {
    console.error('a line before')
    console.error('taiyaku serve listening on http://127.0.0.1:' + server.address().port)
  })
}
`

// Keeps the entries in a file, and refuses every command but the four the script may use. A port that
// nothing listens on could already be another run's, so it is not taken off the tailnet either.
// Beside TRY_BREAK, `-publish` and `-off` name what goes wrong: alone the command is refused, with
// `-conflicts` another change gets in first, with `-killed` the script ends before it hears back, and
// with `-lost` the command fails after it took effect.
const TAILSCALE = `#!${process.execPath}
const { appendFileSync, existsSync, readFileSync, rmSync, writeFileSync } = require('node:fs')
const args = process.argv.slice(2)
const path = process.env.TRY_TAILNET
const end = (why) => { console.error(why); process.exit(1) }
if (!existsSync(path)) end('tailscaled is not running')
const state = JSON.parse(readFileSync(path, 'utf8'))
const port = /--https=(\\d+)/.exec(args.join(' '))?.[1]
const host = 'desk.example:' + port
const broken = process.env.TRY_BREAK + '-' + (args[1] === '--bg' ? 'publish' : 'off')
const running = { BackendState: 'Running', Self: { DNSName: 'desk.example.' } }
const lead = (target) => { state.Web[host] = { Handlers: { '/': { Proxy: target } } } }
const dies = () => {
  if (!existsSync(broken + '-killed')) return
  writeFileSync(broken + '-killed', port)
  process.kill(process.ppid, 'SIGKILL')
  process.exit()
}
const save = () => {
  writeFileSync(path, JSON.stringify(state))
  if (args[2] === 'off') dies()
  if (port && existsSync(broken + '-lost')) end('unexpected EOF')
}
if (args[0] === 'status') console.log(JSON.stringify(running))
else if (args.join(' ') === 'serve status --json') console.log(JSON.stringify(state))
else if (existsSync(broken)) { appendFileSync(broken, '.'); end('access denied') }
else if (existsSync(broken + '-conflicts')) {
  const { times, theirs } = JSON.parse(readFileSync(broken + '-conflicts', 'utf8'))
  if (times === 1) rmSync(broken + '-conflicts')
  else writeFileSync(broken + '-conflicts', JSON.stringify({ times: times - 1, theirs }))
  if (theirs && times === 1) lead(theirs.replace('PORT', port))
  writeFileSync(path, JSON.stringify(state))
  console.error('Another client is changing the serve config; please try again.')
  end('sending serve config: Preconditions failed: etag mismatch')
}
else if (args[1] === '--bg' && port) { dies(); lead(args[3]) }
else if (args[2] === 'off' && port) delete state.Web[host]
else end('unexpected: ' + args.join(' '))
if (args[2] === 'off') fetch('http://127.0.0.1:' + port).then(save, () => end('nothing listens there'))
else save()
`

describe('the command', { timeout: 120_000 }, () => {
  const THEIRS = { 'desk.example:443': { Handlers: { '/': { Proxy: 'http://127.0.0.1:3000' } } } }
  // The port comes from the name, and another run of these tests may be going on this machine.
  const NAME = `try-${process.pid}`
  let bin
  let source
  let dir
  let copy
  let env
  let runs

  before(async () => {
    bin = await mkdtemp(join(tmpdir(), 'try-server-bin-'))
    for (const [program, text] of [['taiyaku', TAIYAKU], ['tailscale', TAILSCALE]]) {
      await writeFile(join(bin, program), text, { mode: 0o755 })
    }
  })

  after(() => rm(bin, { recursive: true, force: true }))

  beforeEach(() => {
    source = join(scratch, 'library.db')
    dir = join(scratch, 'taiyaku-try', NAME)
    copy = join(dir, 'library', 'library.db')
    runs = []
    env = {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      XDG_CACHE_HOME: scratch,
      TAIYAKU_TRY_DB: source,
      TRY_BREAK: join(scratch, 'break'),
      TRY_LOG: join(scratch, 'log'),
      TRY_TAILNET: join(scratch, 'tailnet.json'),
    }
    writeFileSync(env.TRY_TAILNET, JSON.stringify({ Web: THEIRS }))
    using db = new DatabaseSync(source)
    db.exec(`
      CREATE TABLE user (id INTEGER PRIMARY KEY, name TEXT, role TEXT, password TEXT, can_stamp INTEGER);
      INSERT INTO user (name, role, can_stamp)
        VALUES ('reader', 'user', 1), ('owner', 'admin', 1), ('second', 'admin', 0);
      CREATE TABLE root (id INTEGER PRIMARY KEY, keeps_documents INTEGER);
      INSERT INTO root (keeps_documents) VALUES (0), (1);
    `)
  })

  afterEach(async () => {
    for (const pid of await serversLeft()) process.kill(pid, 'SIGKILL')
    for (const { child, ended } of runs) {
      child.kill('SIGKILL')
      await ended
    }
  })

  // Runs the command on a build that is there already, or one that never ends.
  function start(args = [], { builds = true } = {}) {
    const driver = `
      const { main } = await import(process.argv[1])
      const build = async () => process.argv[2] || new Promise(() => setInterval(() => {}, 1000))
      await main(process.argv.slice(3), { build })
    `
    const taiyaku = builds ? join(bin, 'taiyaku') : ''
    const child = spawn(
      process.execPath,
      ['--input-type=module', '-e', driver, SCRIPT, taiyaku, NAME, ...args],
      { env, stdio: ['ignore', 'pipe', 'pipe'] },
    )
    const run = { child, out: '', ended: once(child, 'close') }
    for (const stream of [child.stdout, child.stderr]) stream.on('data', (part) => (run.out += part))
    runs.push(run)
    return run
  }

  async function until(what, met) {
    for (const end = Date.now() + 20_000; Date.now() < end; await sleep(10)) if (await met()) return
    assert.fail(`never ${what}: ${runs.map(({ out }) => out).join('\n')}`)
  }

  async function ready(run) {
    await until('ready', () => {
      assert.equal(run.child.exitCode, null, run.out)
      return run.out.includes('Stop it with')
    })
    const { pid, url } = JSON.parse(readFileSync(join(dir, 'running.json'), 'utf8'))
    const port = Number(new URL(url).port)
    return { pid, url, port, ask: (path = '/') => fetch(`http://localhost:${port}${path}`) }
  }

  async function endOf(run) {
    const [code] = await run.ended
    return { code, out: run.out }
  }

  const stop = (run, signal = 'SIGTERM') => {
    run.child.kill(signal)
    return endOf(run)
  }

  const tailnet = () => JSON.parse(readFileSync(env.TRY_TAILNET, 'utf8'))
  const web = () => tailnet().Web
  const entryTo = (port, target = port) => ({
    [`desk.example:${port}`]: { Handlers: { '/': { Proxy: `http://127.0.0.1:${target}` } } },
  })
  const conflict = (action, trouble) =>
    writeFileSync(`${env.TRY_BREAK}-${action}-conflicts`, JSON.stringify(trouble))

  async function serversLeft() {
    const ps = spawn('ps', ['-A', '-ww', '-o', 'pid=', '-o', 'args='])
    let list = ''
    for await (const part of ps.stdout) list += part
    return list.split('\n').filter((line) => line.includes(`--db ${scratch}`)).map((line) => parseInt(line))
  }

  async function nothingLeft() {
    assert.deepEqual(web(), THEIRS)
    assert.equal(existsSync(join(dir, 'running.json')), false)
    assert.equal(existsSync(join(dir, 'published')), false)
    assert.deepEqual(await serversLeft(), [])
  }

  // Leaves the port of a run that was killed on the tailnet, and nothing that listens on it.
  async function killedRun() {
    const run = start()
    const { port } = await ready(run)
    await stop(run, 'SIGKILL')
    for (const pid of await serversLeft()) process.kill(pid)
    await until('gone', async () => (await serversLeft()).length === 0)
    return port
  }

  test('serves a paused copy signed in, and leaves nothing behind', async () => {
    const before = readFileSync(source)
    const run = start(['--', '--log-requests', 'log.jsonl'])
    const { pid, url, port, ask } = await ready(run)
    assert.equal(pid, run.child.pid)
    assert.equal(url, `https://desk.example:${port}/`)
    assert.deepEqual(web(), { ...THEIRS, ...entryTo(port) })
    for (const shown of [url, `http://localhost:${port}/`, 'owner', 'pw', dir, `kill ${pid}`]) {
      assert.ok(run.out.includes(shown), `${shown} in ${run.out}`)
    }
    assert.equal(await (await ask()).text(), 'taiyaku_session=owner')
    // As `tailscale serve` passes a request on, with the Host the browser asked for.
    const passedOn = get({ host: '127.0.0.1', port, headers: { Host: `desk.example:${port}` } })
    const [answer] = await once(passedOn, 'response')
    answer.resume()
    assert.equal(answer.statusCode, 200)
    {
      using db = new DatabaseSync(copy, { readOnly: true })
      const left = 'SELECT count(*) AS n FROM root WHERE paused_at IS NULL OR keeps_documents'
      assert.equal(db.prepare(left).get().n, 0)
      assert.equal(db.prepare('SELECT count(*) AS n FROM user WHERE can_stamp').get().n, 0)
    }
    const [password, serve] = readFileSync(env.TRY_LOG, 'utf8').trim().split('\n')
    assert.match(password, /^library user password owner --db /)
    assert.equal(
      serve,
      `serve --db ${copy} --cache ${dir}/cache --web ${dir}/dist --addr 127.0.0.1:0 ` +
        '--trusted-proxy 127.0.0.1 --insecure-cookies --log-requests log.jsonl',
    )

    const second = await endOf(start())
    assert.equal(second.code, 1)
    assert.ok(second.out.includes(url) && second.out.includes(String(pid)), second.out)
    assert.equal((await ask()).status, 200)

    // Signals sent again while it stops change nothing.
    for (let i = 0; i < 20; i++) {
      run.child.kill(['SIGTERM', 'SIGINT', 'SIGHUP'][i % 3])
      await sleep(5)
    }
    assert.equal((await endOf(run)).code, 0, run.out)
    await nothingLeft()
    assert.deepEqual(readFileSync(source), before)
  })

  test("passes none of its caller's settings on to taiyaku", async () => {
    Object.assign(env, { TAIYAKU_STUMP_URL: 'http://stump.example', TAIYAKU_STUMP_KEY: 'key' })
    const run = start()
    await ready(run)
    assert.equal(readFileSync(`${env.TRY_LOG}-settings`, 'utf8'), 'library:\nserve:\n')
    await stop(run)
  })

  test('copies what is beside the real library when it is named by a link', async () => {
    using db = new DatabaseSync(source)
    // Left in the `-wal` for as long as this connection is open.
    db.exec("PRAGMA journal_mode = WAL; UPDATE user SET name = 'renamed' WHERE name = 'owner'")
    await mkdir(`${source}.custom-covers`)
    writeFileSync(join(`${source}.custom-covers`, 'first'), 'a cover')
    const link = join(scratch, 'link.db')
    symlinkSync(source, link)
    env.TAIYAKU_TRY_DB = link
    const run = start()
    const { ask } = await ready(run)
    assert.equal(await (await ask()).text(), 'taiyaku_session=renamed')
    assert.deepEqual(readdirSync(`${copy}.custom-covers`), ['first'])
    await stop(run)
  })

  test('says a server is still starting, and stops during the build', async () => {
    const run = start([], { builds: false })
    await until('claimed', () => existsSync(join(dir, 'running.json')))
    const second = await endOf(start())
    assert.equal(second.code, 1)
    assert.match(second.out, new RegExp(`still starting.*${run.child.pid}`))
    assert.equal((await stop(run, 'SIGINT')).code, 0)
    await nothingLeft()
  })

  test('says how to take a port off the tailnet when it could not', async () => {
    const run = start()
    const { port } = await ready(run)
    writeFileSync(`${env.TRY_BREAK}-off`, '')
    const { code, out } = await stop(run)
    assert.equal(code, 1)
    assert.match(out, new RegExp(`tailscale serve --https=${port} off.*access denied`, 's'))
    assert.equal(readFileSync(`${env.TRY_BREAK}-off`, 'utf8'), '.', 'tried once')
    assert.equal(existsSync(join(dir, 'running.json')), false)
    assert.deepEqual(await serversLeft(), [])
    // The entry left behind does not take the name's port away.
    await rm(`${env.TRY_BREAK}-off`)
    const next = start()
    assert.equal((await ready(next)).port, port)
    await stop(next)
    await nothingLeft()
  })

  test("leaves the port alone when somebody else's entry has replaced its own", async () => {
    const run = start()
    const { port } = await ready(run)
    const replaced = { ...THEIRS, ...entryTo(port, 3000) }
    writeFileSync(env.TRY_TAILNET, JSON.stringify({ Web: replaced }))
    assert.equal((await stop(run)).code, 0)
    assert.deepEqual(web(), replaced)
  })

  test("passes over a port that is somebody else's on the tailnet", async () => {
    const first = firstPort(NAME)
    const https = { TCP: { [first]: { HTTPS: true } } }
    const taken = {
      'a raw TCP forward': { TCP: { [first]: { TCPForward: '127.0.0.1:5432' } }, Web: THEIRS },
      'a serve in a terminal': { Web: THEIRS, Foreground: { one: { ...https, Web: entryTo(first) } } },
      'a server that is down': { ...https, Web: { ...THEIRS, ...entryTo(first) } },
    }
    for (const [what, before] of Object.entries(taken)) {
      writeFileSync(env.TRY_TAILNET, JSON.stringify(before))
      const run = start()
      const { url, port } = await ready(run)
      assert.notEqual(port, first, what)
      assert.equal(url, `https://desk.example:${port}/`)
      assert.equal((await stop(run)).code, 0)
      assert.deepEqual(tailnet(), before, what)
    }
  })

  test('tries again when another change to the tailnet gets in first', async () => {
    conflict('publish', { times: 3 })
    const run = start()
    const { url, port } = await ready(run)
    assert.equal(url, `https://desk.example:${port}/`)
    conflict('off', { times: 3 })
    assert.equal((await stop(run)).code, 0, run.out)
    await nothingLeft()
  })

  test('gives up when other changes keep getting in first, and keeps its port', async () => {
    const run = start()
    const { port } = await ready(run)
    conflict('off', { times: 1000 })
    const { code, out } = await stop(run)
    assert.equal(code, 1)
    assert.match(out, new RegExp(`tailscale serve --https=${port} off.*etag mismatch`, 's'))
    await rm(`${env.TRY_BREAK}-off-conflicts`)
    const next = start()
    assert.equal((await ready(next)).port, port)
    await stop(next)
    await nothingLeft()
  })

  test('leaves alone what somebody publishes at its port between two tries', async () => {
    conflict('publish', { times: 1, theirs: 'http://127.0.0.1:PORT' })
    const refused = start()
    const { url, port } = await ready(refused)
    assert.equal(url, `http://localhost:${port}/`)
    assert.match(refused.out, /somebody else/)
    assert.equal((await stop(refused)).code, 0)
    assert.deepEqual(web(), { ...THEIRS, ...entryTo(port) })

    writeFileSync(env.TRY_TAILNET, JSON.stringify({ Web: THEIRS }))
    const run = start()
    const published = await ready(run)
    conflict('off', { times: 1, theirs: 'http://127.0.0.1:3000' })
    assert.equal((await stop(run)).code, 0, run.out)
    assert.deepEqual(web(), { ...THEIRS, ...entryTo(published.port, 3000) })
  })

  test('leaves alone what somebody publishes at its port during its last try', async () => {
    conflict('publish', { times: 11, theirs: 'http://127.0.0.1:PORT' })
    const run = start()
    const { port } = await ready(run)
    assert.match(run.out, /etag mismatch/)
    assert.equal((await stop(run)).code, 0, run.out)
    assert.deepEqual(web(), { ...THEIRS, ...entryTo(port) })
  })

  test('takes its port off the tailnet when publishing failed after it took effect', async () => {
    writeFileSync(`${env.TRY_BREAK}-publish-lost`, '')
    const run = start()
    const { url, port } = await ready(run)
    assert.equal(url, `http://localhost:${port}/`)
    assert.match(run.out, new RegExp(`none, because .*unexpected EOF\n.*port ${port} .*tries to take it off`))
    assert.deepEqual(web(), { ...THEIRS, ...entryTo(port) })
    assert.equal((await stop(run)).code, 0, run.out)
    await nothingLeft()
  })

  test('takes off what a killed run left when it may not publish that again', async () => {
    const port = await killedRun()
    writeFileSync(`${env.TRY_BREAK}-publish`, '')
    const next = start()
    assert.equal((await ready(next)).port, port)
    assert.match(next.out, new RegExp(`access denied\n.*port ${port} .*tries to take it off`))
    assert.equal((await stop(next)).code, 0, next.out)
    await nothingLeft()
  })

  // Listens on `port` and answers, as the stand-in for `tailscale` asks of what it takes off.
  async function occupy(t, port) {
    const other = createServer((_, res) => res.end()).listen(port, '127.0.0.1')
    t.after(() => other.close())
    await once(other, 'listening')
    return other
  }

  test("names a killed run's port that another program has now, and leaves it on the tailnet", async (t) => {
    const port = await killedRun()
    await occupy(t, port)
    const run = start()
    const { url, port: next } = await ready(run)
    assert.equal(url, `https://desk.example:${next}/`)
    assert.match(run.out, new RegExp(`port ${port} .*killed run.* tailscale serve --https=${port} off\n`))
    assert.equal((await stop(run)).code, 0, run.out)
    assert.deepEqual(web(), { ...THEIRS, ...entryTo(port) })
  })

  test("says nothing of a killed run's port once its entry is gone", async (t) => {
    for (const entryNow of [() => ({}), (port) => entryTo(port, 3000)]) {
      const port = await killedRun()
      const other = await occupy(t, port)
      const left = { ...THEIRS, ...entryNow(port) }
      writeFileSync(env.TRY_TAILNET, JSON.stringify({ Web: left }))
      const run = start()
      await ready(run)
      assert.doesNotMatch((await stop(run)).out, new RegExp(`port ${port}`))
      assert.deepEqual(web(), left)
      other.close()
    }
  })

  test("keeps a killed run's port when it cannot publish another", async (t) => {
    const port = await killedRun()
    const other = await occupy(t, port)
    writeFileSync(`${env.TRY_BREAK}-publish`, '')
    const run = start()
    assert.notEqual((await ready(run)).port, port)
    assert.equal((await stop(run)).code, 0, run.out)

    other.close()
    await rm(`${env.TRY_BREAK}-publish`)
    const next = start()
    assert.equal((await ready(next)).port, port)
    assert.doesNotMatch((await stop(next)).out, /killed run/)
    await nothingLeft()
  })

  test('claims no port that is off the tailnet when taking it off failed after that', async () => {
    writeFileSync(`${env.TRY_BREAK}-off-lost`, '')
    const run = start()
    const { port } = await ready(run)
    assert.deepEqual(web(), { ...THEIRS, ...entryTo(port) })
    assert.equal((await stop(run)).code, 0, run.out)
    await nothingLeft()

    await rm(`${env.TRY_BREAK}-off-lost`)
    const theirs = { ...THEIRS, ...entryTo(port) }
    writeFileSync(env.TRY_TAILNET, JSON.stringify({ Web: theirs }))
    const next = start()
    assert.notEqual((await ready(next)).port, port)
    assert.equal((await stop(next)).code, 0)
    assert.deepEqual(web(), theirs)
  })

  test('keeps its port when it cannot tell whether that is off the tailnet', async () => {
    const run = start()
    const { port } = await ready(run)
    const before = readFileSync(env.TRY_TAILNET)
    await rm(env.TRY_TAILNET)
    const { code, out } = await stop(run)
    assert.equal(code, 1)
    assert.match(out, new RegExp(`tailscale serve --https=${port} off.*tailscaled is not running`, 's'))

    writeFileSync(env.TRY_TAILNET, before)
    const next = start()
    assert.equal((await ready(next)).port, port)
    await stop(next)
    await nothingLeft()
  })

  for (const action of ['publish', 'off']) {
    test(`claims nobody else's entry after it was killed during ${action}`, async () => {
      const killed = `${env.TRY_BREAK}-${action}-killed`
      writeFileSync(killed, '')
      const run = start()
      if (action === 'off') {
        await ready(run)
        run.child.kill()
      }
      await run.ended
      assert.equal(run.child.signalCode, 'SIGKILL', run.out)
      assert.deepEqual(web(), THEIRS)
      for (const pid of await serversLeft()) process.kill(pid)
      await until('gone', async () => (await serversLeft()).length === 0)

      const port = Number(readFileSync(killed, 'utf8'))
      const theirs = { ...THEIRS, ...entryTo(port) }
      writeFileSync(env.TRY_TAILNET, JSON.stringify({ Web: theirs }))
      await rm(killed)
      const next = start()
      assert.notEqual((await ready(next)).port, port)
      assert.equal((await stop(next)).code, 0)
      assert.deepEqual(web(), theirs)
    })
  }

  test('serves this machine alone without a working tailscale', async () => {
    await rm(env.TRY_TAILNET)
    const run = start()
    assert.match((await ready(run)).url, /^http:\/\/localhost:\d+\/$/)
    assert.match(run.out, /tailscaled is not running/)
    assert.equal((await stop(run)).code, 0)

    writeFileSync(env.TRY_TAILNET, JSON.stringify({ Web: THEIRS }))
    writeFileSync(`${env.TRY_BREAK}-publish`, '')
    const refused = start()
    assert.match((await ready(refused)).url, /^http:\/\/localhost:\d+\/$/)
    assert.match(refused.out, /access denied/)
    assert.equal((await stop(refused)).code, 0)
    await nothingLeft()
  })

  for (const address of ['127.0.0.1', '::1']) {
    test(`takes another port when its own is in use on ${address}`, async (t) => {
      const first = firstPort(NAME)
      const other = createServer().listen(first, address)
      t.after(() => other.close())
      try {
        await once(other, 'listening')
      } catch (error) {
        // Taken by another program is as good.
        if (error.code !== 'EADDRINUSE') return t.skip(`this machine has no ${address}`)
      }
      const run = start()
      const { url, port, ask } = await ready(run)
      assert.notEqual(port, first)
      assert.equal(url, `https://desk.example:${port}/`)
      assert.equal((await ask()).status, 200)
      await stop(run)
      await nothingLeft()
    })
  }

  test('advises --fresh when the password no longer works, and --fresh mends it', async () => {
    const first = start()
    await ready(first)
    await stop(first)
    {
      using db = new DatabaseSync(copy)
      db.exec("UPDATE user SET password = 'changed'")
    }
    const { code, out } = await endOf(start())
    assert.equal(code, 1)
    assert.match(out, /answered 401.*--fresh/)
    await nothingLeft()

    const login = start(['--login'])
    assert.equal((await (await ready(login)).ask()).status, 401)
    await stop(login)

    const fresh = start(['--fresh'])
    assert.equal((await (await ready(fresh)).ask()).status, 200)
    await stop(fresh)
    await nothingLeft()
  })

  test('shows what a server said that ended before it listened', async () => {
    writeFileSync(`${env.TRY_BREAK}-serve`, '')
    const { code, out } = await endOf(start())
    assert.equal(code, 1)
    assert.match(out, /cannot read this library[^]*--fresh/)
    await nothingLeft()
  })

  test('ends when its server ends', async () => {
    const run = start()
    const { ask } = await ready(run)
    await ask('/end')
    const { code, out } = await endOf(run)
    assert.equal(code, 1)
    assert.match(out, /server ended.*4/)
    await nothingLeft()
  })

  test('serves no copy whose password step failed', async () => {
    writeFileSync(`${env.TRY_BREAK}-library`, '')
    const { code, out } = await endOf(start())
    assert.equal(code, 1)
    assert.match(out, /cannot read this library/)
    await nothingLeft()
    await rm(`${env.TRY_BREAK}-library`)
    const run = start()
    await ready(run)
    assert.match(run.out, /new copy/)
    await stop(run)
  })

  test('starts no second server on the copy a killed run was serving', async () => {
    const run = start()
    const { port } = await ready(run)
    const [left] = await serversLeft()
    await stop(run, 'SIGKILL')
    const { code, out } = await endOf(start(['--fresh']))
    assert.equal(code, 1)
    assert.match(out, new RegExp(`kill ${left}\\b`))
    assert.deepEqual(await serversLeft(), [left])
    process.kill(left)
    await until('gone', async () => (await serversLeft()).length === 0)
    // The port that the killed run left on the tailnet is this name's still.
    const next = start()
    assert.equal((await ready(next)).port, port)
    await stop(next)
    await nothingLeft()
  })

  test('asks for a library, and for one that is there', async () => {
    env.TAIYAKU_TRY_DB = join(scratch, 'gone.db')
    assert.match((await endOf(start())).out, /no library at .*gone\.db/)
    env.TAIYAKU_TRY_DB = ''
    assert.match((await endOf(start())).out, /--db.*TAIYAKU_TRY_DB/)
    assert.equal(existsSync(dir), false)
  })
})
