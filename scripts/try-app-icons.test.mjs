// Tests for the try colour of clients/ios/scripts/render-app-icon.sh, and for the check of that colour in
// inject-build-info.sh, run as `node --test` (node's own runner, no install). The stand-ins for
// rsvg-convert and magick copy their input, so a "PNG" here is the text of the SVG it was made from.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, beforeEach, describe, test } from 'node:test'
import { fileURLToPath } from 'node:url'

const IOS = fileURLToPath(new URL('../clients/ios/', import.meta.url))
const TEAL = '#14897d,#0f766e,#0a5c55,#32ccb4'
const RED = /#(bf3c21|b0361d|9b2c15|ff9d88)/i

// A hook exports `GIT_DIR` and its kin, which would lead the scripts to this repository.
const ENV = Object.fromEntries(
  Object.entries(process.env).filter(([name]) => !/^(GIT_|TAIYAKU_|TARGET_BUILD_DIR$|INFOPLIST_PATH$)/.test(name)),
)

// FAILS names the one that fails, on its fifth call.
const FAIL = `#!/bin/sh
if [ "$(basename "$0")" = "$FAILS" ]; then
  echo >>"$CALLS"
  [ "$(($(wc -l <"$CALLS")))" -eq 5 ] && exit 1
fi
`
const STAND_INS = {
  'rsvg-convert': `${FAIL}cp "$5" "$7"\n`,
  magick: `${FAIL}for out; do :; done\ncp "$1" "\${out#PNG24:}"\n`,
}

let scratch
let ios

beforeEach(() => {
  scratch = mkdtempSync(join(tmpdir(), 'try-app-icons-'))
  ios = join(scratch, 'clients/ios')
  cpSync(join(IOS, 'scripts'), join(ios, 'scripts'), { recursive: true })
  cpSync(join(IOS, 'Resources/AppIcon'), join(ios, 'Resources/AppIcon'), { recursive: true })
  // The script skips a PNG newer than its sources, and macOS's bash compares whole seconds, so
  // sources as new as the render would be rendered every time and hide a skip.
  const past = new Date(Date.now() - 3_600_000)
  for (const path of readdirSync(ios, { recursive: true })) utimesSync(join(ios, path), past, past)
  mkdirSync(join(scratch, 'bin'))
  for (const [name, text] of Object.entries(STAND_INS)) {
    writeFileSync(join(scratch, 'bin', name), text)
    chmodSync(join(scratch, 'bin', name), 0o755)
  }
})

afterEach(() => rmSync(scratch, { recursive: true, force: true }))

function run(colour, env = {}) {
  return spawnSync('bash', [join(ios, 'scripts/render-app-icon.sh')], {
    encoding: 'utf8',
    env: {
      ...ENV,
      ...(colour === undefined ? {} : { TAIYAKU_TRY_ICON: colour }),
      ...env,
      PATH: `${join(scratch, 'bin')}:${ENV.PATH}`,
    },
  })
}

function render(colour) {
  const { status, stderr } = run(colour)
  assert.equal(status, 0, stderr)
}

const failing = (program) => ({ FAILS: program, CALLS: join(scratch, `${program}-calls`) })

const assets = () => join(ios, 'App/Assets.xcassets')

// Every icon and preview, by its path in the asset catalogue.
function outputs(read = (path) => readFileSync(path, 'utf8')) {
  if (!existsSync(assets())) return {}
  const paths = readdirSync(assets(), { recursive: true }).filter((path) => path.endsWith('.png'))
  return Object.fromEntries(paths.sort().map((path) => [path, read(join(assets(), path))]))
}

describe('the app icons in a try colour', () => {
  test('recolours every icon and preview', () => {
    render()
    const regular = outputs()
    render(TEAL)
    const teal = outputs()
    assert.deepEqual(Object.keys(teal), Object.keys(regular))
    assert.deepEqual(Object.keys(teal).filter((path) => RED.test(teal[path])), [])
    // By gradient stop: all three light colours present would not show two of them swapped.
    const light = teal['AppIcon.appiconset/AppIcon-Light.png']
    assert.match(light, /offset="0%" stop-color="#14897d"/)
    assert.match(light, /offset="55%" stop-color="#0f766e"/)
    assert.match(light, /offset="100%" stop-color="#0a5c55"/)
    assert.match(teal['AppIcon.appiconset/AppIcon-Dark.png'], /#32ccb4/)
    const tinted = Object.keys(teal).filter((path) => path.endsWith('Tinted.png'))
    assert.notEqual(tinted.length, 0)
    for (const path of tinted) assert.equal(teal[path], regular[path], path)
  })

  test('a regular render after a try one is red again', () => {
    render()
    const regular = outputs()
    render(TEAL)
    assert.notDeepEqual(outputs(), regular)
    render()
    assert.deepEqual(outputs(), regular)
  })

  test('a render cut short is done again', () => {
    render()
    const regular = outputs()
    const { status } = run(TEAL, failing('magick'))
    assert.notEqual(status, 0)
    assert.notDeepEqual(outputs(), regular)
    render()
    assert.deepEqual(outputs(), regular)
  })

  // `--main` builds from a checkout without new files only, and would refuse its own.
  test('a render cut short leaves no unfinished file', () => {
    for (const program of ['rsvg-convert', 'magick']) {
      assert.notEqual(run(undefined, failing(program)).status, 0)
      const names = readdirSync(assets(), { recursive: true, withFileTypes: true })
      const others = names.filter((entry) => entry.isFile() && !entry.name.endsWith('.png'))
      assert.deepEqual(others.map(({ name }) => name), [], program)
    }
  })

  test('a second render in one colour writes nothing', () => {
    render(TEAL)
    const times = outputs((path) => statSync(path).mtimeMs)
    assert.notEqual(Object.keys(times).length, 0)
    render(TEAL)
    assert.deepEqual(outputs((path) => statSync(path).mtimeMs), times)
  })

  test('refuses what is not four colours', () => {
    render()
    const times = outputs((path) => statSync(path).mtimeMs)
    for (const colour of ['#14897d', 'red,green,blue,teal', `${TEAL},#000000`, `x${TEAL}`]) {
      assert.equal(run(colour).status, 2, colour)
      assert.deepEqual(outputs((path) => statSync(path).mtimeMs), times, colour)
    }
  })
})

describe('the check of the icons in an Xcode build', () => {
  // With a key the script removes, so that a refusal that comes too late shows.
  const PLIST =
    '<?xml version="1.0" encoding="UTF-8"?>\n' +
    '<plist version="1.0"><dict><key>TaiyakuGitCommit</key><string>earlier</string></dict></plist>\n'
  const LANE = { TAIYAKU_TRY_LANE: 'ios-lane', TAIYAKU_TRY_ACCENT: '#159084', TAIYAKU_TRY_READER_ACCENT: '#32ccb4' }
  const RENDER_AGAIN = /^error: .*clients\/ios\/scripts\/render-app-icon\.sh/
  const TRY_AGAIN = /^error: .*scripts\/try-app\.mjs/

  const plist = () => join(scratch, 'Info.plist')

  // Xcode names the plist in these two variables.
  function inject(env, args = []) {
    writeFileSync(plist(), PLIST)
    return spawnSync('bash', [join(ios, 'scripts/inject-build-info.sh'), ...args], {
      encoding: 'utf8',
      env: { ...ENV, ...env },
    })
  }

  const build = (env) => inject({ ...env, TARGET_BUILD_DIR: scratch, INFOPLIST_PATH: 'Info.plist' })

  function refuses(env, repair) {
    const { status, stderr } = build(env)
    assert.equal(status, 1, stderr)
    assert.match(stderr, repair)
    assert.equal(readFileSync(plist(), 'utf8'), PLIST)
  }

  // PlistBuddy, which puts the lane in, is on macOS alone: elsewhere only the check itself can pass.
  const takes = ({ stderr }) => assert.doesNotMatch(stderr, /^error:/m)

  test('refuses a regular build with the icons of a try app', () => {
    render(TEAL)
    refuses({}, RENDER_AGAIN)
    render()
    const { status, stderr } = build({})
    assert.equal(status, 0, stderr)
  })

  test("refuses a lane's build with the regular icons", () => {
    render()
    refuses(LANE, TRY_AGAIN)
    render(TEAL)
    takes(build(LANE))
  })

  test('refuses either build when the icons were not finished', () => {
    render(TEAL)
    assert.notEqual(run(undefined, failing('magick')).status, 0)
    refuses({}, RENDER_AGAIN)
    refuses(LANE, TRY_AGAIN)
  })

  test('leaves a plist that is given by hand unchecked', () => {
    render(TEAL)
    const { status, stderr } = inject({}, ['--plist', plist()])
    assert.equal(status, 0, stderr)
    render()
    takes(inject(LANE, ['--plist', plist()]))
  })
})
