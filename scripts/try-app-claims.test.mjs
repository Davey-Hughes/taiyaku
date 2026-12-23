// Tests for scripts/try-app-claims.mjs, run as `node --test` (node's own runner, no install).
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import {
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, beforeEach, describe, test } from 'node:test'
import { setTimeout as sleep } from 'node:timers/promises'
import { pathToFileURL } from 'node:url'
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
import { turnOn } from './try-server.mjs'

const SCRIPT = pathToFileURL(join(import.meta.dirname, 'try-app-claims.mjs')).href
const XDG = ['XDG_CONFIG_HOME', 'XDG_STATE_HOME']
const before = Object.fromEntries(XDG.map((name) => [name, process.env[name]]))

let scratch
let state

beforeEach(() => {
  // Real, as the claims keep it: macOS's temporary directory is behind a link.
  scratch = realpathSync(mkdtempSync(join(tmpdir(), 'try-app-claims-')))
  process.env.XDG_CONFIG_HOME = join(scratch, 'config')
  process.env.XDG_STATE_HOME = join(scratch, 'state')
  state = join(scratch, 'state', 'taiyaku')
})

afterEach(() => {
  for (const [name, value] of Object.entries(before)) {
    if (value === undefined) delete process.env[name]
    else process.env[name] = value
  }
  rmSync(scratch, { recursive: true, force: true })
})

function worktree(name) {
  const path = join(scratch, 'worktrees', name)
  mkdirSync(path, { recursive: true })
  return path
}

const claim = (lane, { from = worktree(lane), limit = 2 } = {}) =>
  claimColour({ lane, worktree: from, limit })

const release = (lane) => releaseColour(lane, { from: worktreeOf(lane) })

// WCAG's contrast ratio between two #rrggbb colours.
function contrast(...colours) {
  const luminance = (colour) => {
    const [r, g, b] = [1, 3, 5].map((i) => {
      const value = Number.parseInt(colour.slice(i, i + 2), 16) / 255
      return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4
    })
    return 0.2126 * r + 0.7152 * g + 0.0722 * b
  }
  const [dark, light] = colours.map(luminance).sort((a, b) => a - b)
  return (light + 0.05) / (dark + 0.05)
}

describe('the colours', () => {
  test('are the four of the table, in its order', () => {
    assert.deepEqual(
      COLOURS.map(({ name, icon, accent, readerAccent }) => [name, ...icon, accent, readerAccent].join(' ')),
      [
        'blue #2f78d6 #2563b8 #1b4f99 #84baff #3e82d9 #84baff',
        'teal #14897d #0f766e #0a5c55 #32ccb4 #159084 #32ccb4',
        'violet #7f62e3 #6a48cf #5536b0 #c0aaff #886de5 #c0aaff',
        'green #4c8a2b #3f7722 #316019 #84c957 #50902d #84c957',
      ],
    )
  })

  // The regular app's red has 3.90, 4.36 and 9.21 on the same grounds: white and a dark settings row for
  // the accent, the reader's ink for its own.
  test('read as well as the regular red', () => {
    for (const { name, accent, readerAccent } of COLOURS) {
      for (const [colour, ground, regular] of [
        [accent, '#ffffff', 3.9],
        [accent, '#1c1c1e', 4.36],
        [readerAccent, '#15130f', 9.21],
      ]) {
        const has = contrast(colour, ground)
        assert.ok(has >= regular - 0.05, `${name}: ${colour} on ${ground} has ${has.toFixed(2)}`)
      }
    }
  })

  test('gives blue, then teal, and the same one again', async () => {
    assert.equal(await claim('a'), COLOURS[0])
    assert.equal(await claim('b'), COLOURS[1])
    assert.equal(await claim('a'), COLOURS[0])
    assert.deepEqual(Object.keys(readClaims()), ['blue', 'teal'])
  })

  test('stops when none is free', async () => {
    await claim('a')
    await claim('b')
    await assert.rejects(claim('c'), (error) => {
      assert.match(error.message, /blue: a.*teal: b/s)
      assert.match(error.message, /--release/)
      return true
    })
    assert.equal((await claim('c', { limit: 3 })).name, 'violet')
  })

  test('lets a lane keep its colour when the limit is lowered', async () => {
    await claim('a')
    await claim('b')
    assert.equal((await claim('b', { limit: 1 })).name, 'teal')
    await release('a')
    await release('b')
    await claim('c', { limit: 1 })
    await assert.rejects(claim('d', { limit: 1 }), /blue: c/)
  })

  test('takes over the colour of a worktree that is gone', async () => {
    await claim('a')
    await claim('b')
    await recordInstall({ colour: 'blue', commit: 'abc', migrations: ['v1'] })
    rmSync(worktree('a'), { recursive: true })
    assert.equal((await claim('c')).name, 'blue')
    const { lane, migrations } = readClaims().blue
    assert.deepEqual({ lane, migrations }, { lane: 'c', migrations: ['v1'] })
  })

  test('refuses one name from two worktrees that both exist', async () => {
    const first = worktree('first')
    await claim('a', { from: first })
    await assert.rejects(claim('a', { from: worktree('second') }), (error) => error.message.includes(first))
    assert.equal(readClaims().blue.worktree, first)
  })

  test('knows a worktree however its path is written', async () => {
    const real = worktree('real')
    const link = join(scratch, 'link')
    symlinkSync(real, link)
    for (const from of [`${real}/`, link, real]) {
      assert.equal((await claim('a', { from })).name, 'blue', from)
      assert.equal(readClaims().blue.worktree, real, from)
    }
  })

  test('follows a lane whose worktree moved', async () => {
    const first = worktree('first')
    await claim('a', { from: first })
    rmSync(first, { recursive: true })
    const second = worktree('second')
    assert.equal((await claim('a', { from: second })).name, 'blue')
    assert.equal(readClaims().blue.worktree, second)
  })

  // The lock is held here until both wait for it, so that the two are sure to be at once.
  test('gives one free colour to one of two at once', async (t) => {
    await claim('a')
    const lock = await turnOn(join(state, 'try-apps.lock'))
    t.after(() => lock.isOpen && lock.close())
    const code = `
      const { claimColour } = await import(process.argv[1])
      const claim = { lane: process.argv[2], worktree: process.argv[3], limit: 2 }
      console.log((await claimColour(claim)).name)
    `
    const runs = ['b', 'c'].map((lane) => {
      const args = ['--input-type=module', '-e', code, SCRIPT, lane, worktree(lane)]
      const child = spawn(process.execPath, args)
      const run = { out: '', ended: once(child, 'close').then(([status]) => status) }
      for (const stream of [child.stdout, child.stderr]) stream.on('data', (data) => (run.out += data))
      run.spoke = Promise.race([once(child.stdout, 'data'), run.ended])
      return run
    })
    await Promise.all(runs.map((run) => run.spoke))
    for (const run of runs) assert.match(run.out, /^waiting for another lane/)
    lock.close()
    const statuses = await Promise.all(runs.map((run) => run.ended))
    assert.deepEqual(statuses.toSorted(), [0, 1], runs.map((run) => run.out).join('\n'))
    assert.match(runs[statuses.indexOf(0)].out, /\nteal\n$/)
    assert.match(runs[statuses.indexOf(1)].out, /--release/)
  })

  test('a released colour keeps its migrations', async () => {
    await claim('a')
    await recordInstall({ colour: 'blue', commit: 'abc', migrations: ['v1', 'v2'] })
    assert.equal(await release('a'), COLOURS[0])
    const { installedAt, ...entry } = readClaims().blue
    assert.deepEqual(entry, { lane: null, worktree: null, commit: 'abc', migrations: ['v1', 'v2'] })
    assert.equal(new Date(installedAt).toISOString(), installedAt)
    assert.equal(await release('a'), null)
  })

  test('frees a colour only for the worktree that has it', async () => {
    await claim('a')
    const seen = []
    const clean = () => seen.push(readClaims().blue.lane)
    const refuses = (from) => assert.rejects(releaseColour('a', { from, clean }), /"a" has moved/)
    for (const from of [worktree('b'), undefined]) await refuses(from)
    assert.equal(readClaims().blue.lane, 'a')
    assert.deepEqual(seen, [])
    assert.equal(await releaseColour('a', { from: worktree('a'), clean }), COLOURS[0])
    // Before another lane can have the colour.
    assert.deepEqual(seen, ['a'])
    assert.equal(readClaims().blue.lane, null)
    // A lane that has none can have left something too.
    await refuses(worktree('a'))
    assert.equal(await releaseColour('a', { from: undefined, clean }), null)
    assert.equal(seen.length, 2)
  })

  // Another checkout, on a later commit, can have more colours, and shares the claims.
  test('leaves a colour it does not know as it is', async () => {
    const pink = { lane: 'a', worktree: worktree('a'), commit: 'abc', migrations: ['v1'], more: { later: 1 } }
    mkdirSync(state, { recursive: true })
    writeFileSync(join(state, 'try-apps.json'), JSON.stringify({ pink }))
    const says = (error) => error.message.includes('"a" has pink') && error.message.includes(pink.worktree)
    const attempts = [
      () => worktreeOf('a'),
      () => claim('a'),
      () => releaseColour('a', { from: worktree('a') }),
      () => releaseColour('a', { from: undefined }),
    ]
    for (const attempt of attempts) await assert.rejects(async () => attempt(), says)
    assert.deepEqual(readClaims(), { pink })

    assert.equal((await claim('b')).name, 'blue')
    await recordInstall({ colour: 'blue', commit: 'def', migrations: ['v1'] })
    await release('b')
    assert.deepEqual(readClaims().pink, pink)
  })

  test('changes nothing once it was told to stop', { timeout: 20_000 }, async (t) => {
    await claim('a')
    const earlier = readClaims()
    const stopped = { signal: AbortSignal.abort(new Error('stopped')) }
    const clean = () => assert.fail('cleaned')
    const attempts = [
      ({ signal }) => claimColour({ lane: 'b', worktree: worktree('b'), limit: 2, signal }),
      ({ signal }) => releaseColour('a', { from: worktree('a'), clean, signal }),
    ]
    for (const attempt of attempts) await assert.rejects(attempt(stopped), /stopped/)
    assert.deepEqual(readClaims(), earlier)

    t.mock.method(console, 'log', () => {})
    const lock = await turnOn(join(state, 'try-apps.lock'))
    t.after(() => lock.isOpen && lock.close())
    const stopping = new AbortController()
    const waiting = attempts.map((attempt) => assert.rejects(attempt(stopping), { name: 'AbortError' }))
    stopping.abort()
    await Promise.all(waiting)
    lock.close()
    assert.deepEqual(readClaims(), earlier)
  })

  test('one run at a time has a device, and none waits for another device', { timeout: 20_000 }, async (t) => {
    const said = t.mock.method(console, 'log', () => {})
    const locks = []
    t.after(() => locks.forEach((lock) => lock.isOpen && lock.close()))
    // Not a UDID, but devicectl would take it.
    for (const device of ['DEVICE-1', 'DEVICE-2', '../An iPad']) locks.push(await holdDevice(device))
    assert.equal(said.mock.callCount(), 0)
    const stopping = new AbortController()
    const waiting = assert.rejects(holdDevice('DEVICE-1', stopping.signal), { name: 'AbortError' })
    await sleep(500)
    stopping.abort()
    await waiting
    assert.match(said.mock.calls[0].arguments[0], /waiting for another run to finish with DEVICE-1/)
    assert.deepEqual(readdirSync(scratch), ['state'])
  })

  test('records no install for what is not a colour name', async () => {
    const colour = await claim('a')
    const file = join(state, 'try-apps.json')
    const claims = readFileSync(file, 'utf8')
    for (const wrong of ['red', colour]) {
      const install = recordInstall({ colour: wrong, commit: 'abc', migrations: ['v1'] })
      await assert.rejects(install, /no try colour/)
      assert.equal(readFileSync(file, 'utf8'), claims)
    }
  })

  // `readClaims` takes no lock, so the file it reads is never one that is half written.
  test('leaves the claims as they were when a change cannot be written beside them', async () => {
    await claim('a')
    const earlier = readClaims()
    mkdirSync(join(state, 'try-apps.json.new'))
    await assert.rejects(claim('b'), /try-apps\.json\.new/)
    assert.deepEqual(readClaims(), earlier)
  })

  test('never starts empty from a claims file it cannot read', async () => {
    mkdirSync(state, { recursive: true })
    const file = join(state, 'try-apps.json')
    for (const text of ['{"blue":', 'null', '[]', '']) {
      writeFileSync(file, text)
      const namesTheFile = (error) => error.message.includes(file)
      assert.throws(() => readClaims(), namesTheFile, text)
      await assert.rejects(claim('a'), namesTheFile, text)
      assert.equal(readFileSync(file, 'utf8'), text)
    }
  })
})

describe('the settings', () => {
  const GIVEN = { team: 'TEAM123456', device: 'DEVICE-1', bundleId: 'com.example.taiyaku' }
  let file

  beforeEach(() => {
    mkdirSync(join(scratch, 'config', 'taiyaku'), { recursive: true })
    file = join(scratch, 'config', 'taiyaku', 'try-app.json')
  })

  const settings = (value) => {
    writeFileSync(file, JSON.stringify(value))
    return readSettings()
  }

  test('allow two try apps unless they say more, and no more than there are colours', () => {
    assert.deepEqual(settings(GIVEN), { ...GIVEN, tryApps: 2 })
    assert.equal(settings({ ...GIVEN, tryApps: 3 }).tryApps, 3)
    assert.equal(settings({ ...GIVEN, tryApps: 9 }).tryApps, COLOURS.length)
    for (const tryApps of [0, 1.5, '3', null]) {
      assert.throws(() => settings({ ...GIVEN, tryApps }), /try-app\.json.*tryApps/, String(tryApps))
    }
  })

  test('says which setting is missing', () => {
    const says = (key) => (error) => error.message.includes(file) && error.message.includes(key)
    for (const key of Object.keys(GIVEN)) assert.throws(() => readSettings(), says(key), 'no file')
    writeFileSync(file, '{"team":')
    for (const key of Object.keys(GIVEN)) assert.throws(() => readSettings(), says(key), 'broken JSON')
    for (const key of Object.keys(GIVEN)) {
      const { [key]: _, ...rest } = GIVEN
      assert.throws(() => settings(rest), says(key), key)
      assert.throws(() => settings({ ...GIVEN, [key]: '' }), says(key), key)
    }
  })
})
