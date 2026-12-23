// The try apps' settings, and which lane has which colour, for scripts/try-app.mjs.
// docs/superpowers/specs/2026-12-23-try-apps-design.md says why they are kept as they are.
import { existsSync, mkdirSync, readFileSync, realpathSync, renameSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { turnOn } from './try-server.mjs'

// In the order lanes get them: a lane takes the first free one. Teal is second because, with a red-green
// colour deficiency, violet is hard to tell from blue, and green from the regular red. `icon` stands for the
// regular icon's four reds, in the order clients/ios/scripts/render-app-icon.sh takes them. `accent` is
// lighter than the icon's, to read as well as the regular red on a dark ground.
export const COLOURS = [
  {
    name: 'blue',
    icon: ['#2f78d6', '#2563b8', '#1b4f99', '#84baff'],
    accent: '#3e82d9',
    readerAccent: '#84baff',
  },
  {
    name: 'teal',
    icon: ['#14897d', '#0f766e', '#0a5c55', '#32ccb4'],
    accent: '#159084',
    readerAccent: '#32ccb4',
  },
  {
    name: 'violet',
    icon: ['#7f62e3', '#6a48cf', '#5536b0', '#c0aaff'],
    accent: '#886de5',
    readerAccent: '#c0aaff',
  },
  {
    name: 'green',
    icon: ['#4c8a2b', '#3f7722', '#316019', '#84c957'],
    accent: '#50902d',
    readerAccent: '#84c957',
  },
]

// A free Apple account allows three apps on a device, and the regular app is one of them.
const TRY_APPS = 2

const xdg = (variable, fallback) => join(process.env[variable] || join(homedir(), fallback), 'taiyaku')
const settingsFile = () => join(xdg('XDG_CONFIG_HOME', '.config'), 'try-app.json')
const stateDir = () => xdg('XDG_STATE_HOME', '.local/state')
const claimsFile = () => join(stateDir(), 'try-apps.json')

const isObject = (value) => typeof value === 'object' && value !== null && !Array.isArray(value)

// Null when there is no file. One that holds no object is an error, never taken as empty.
function readObject(file) {
  let text
  try {
    text = readFileSync(file, 'utf8')
  } catch (error) {
    if (error.code === 'ENOENT') return null
    throw error
  }
  let value
  try {
    value = JSON.parse(text)
  } catch (error) {
    throw new Error(`${file} cannot be parsed: ${error.message}`)
  }
  if (!isObject(value)) throw new Error(`${file} cannot be parsed: it holds no object`)
  return value
}

export function readSettings() {
  const file = settingsFile()
  const needs = 'it needs "team", "device" and "bundleId"'
  let settings
  try {
    settings = readObject(file)
  } catch (error) {
    throw new Error(`${error.message}; ${needs}`)
  }
  if (settings === null) throw new Error(`no settings at ${file}; ${needs}`)
  const { team, device, bundleId, tryApps = TRY_APPS } = settings
  for (const [key, value] of Object.entries({ team, device, bundleId })) {
    if (typeof value !== 'string' || value === '') throw new Error(`${file} has no "${key}"`)
  }
  if (!Number.isInteger(tryApps) || tryApps < 1) {
    throw new Error(`${file}: "tryApps" has to be a whole number, 1 or more`)
  }
  return { team, device, bundleId, tryApps: Math.min(tryApps, COLOURS.length) }
}

export const readClaims = () => readObject(claimsFile()) ?? {}

// Held while a run changes what is on the device: several devicectl calls at once can hang on the first
// connection to one. Whoever needs the claims too takes this lock first.
export function holdDevice(device, signal) {
  mkdirSync(stateDir(), { recursive: true })
  const lock = join(stateDir(), `try-device-${encodeURIComponent(device)}.lock`)
  return turnOn(lock, signal, `waiting for another run to finish with ${device}`)
}

// Lanes run at the same time, so the claims are read and written back under one lock. The file is renamed
// into place, because `readClaims` takes no lock.
async function changeClaims(change, signal) {
  mkdirSync(stateDir(), { recursive: true })
  const lock = join(stateDir(), 'try-apps.lock')
  using _turn = await turnOn(lock, signal, 'waiting for another lane to finish with the try colours')
  signal?.throwIfAborted()
  const claims = readClaims()
  const result = change(claims)
  writeFileSync(`${claimsFile()}.new`, `${JSON.stringify(claims, null, 2)}\n`)
  renameSync(`${claimsFile()}.new`, claimsFile())
  return result
}

// Looked for under every key: worktrees on different commits share the claims, and one can have a colour
// that is not among another's.
function colourOf(claims, lane) {
  const held = Object.keys(claims).find((name) => claims[name]?.lane === lane)
  const colour = COLOURS.find(({ name }) => name === held)
  if (held !== undefined && colour === undefined) {
    const { worktree } = claims[held]
    const advice = 'this checkout does not know that colour, so run this from one that does'
    throw new Error(`"${lane}" has ${held} in ${worktree}; ${advice}`)
  }
  return colour
}

// Undefined for a lane without a colour.
export function worktreeOf(lane) {
  const claims = readClaims()
  return claims[colourOf(claims, lane)?.name]?.worktree
}

// A worktree that was removed without `--release` holds nothing.
const isHeld = (claim) => Boolean(claim?.lane) && existsSync(claim.worktree)

export async function claimColour({ lane, worktree: path, limit, signal }) {
  // Real, or a trailing slash or a link would make one worktree look like two.
  const worktree = realpathSync(path)
  return changeClaims((claims) => {
    // Looked for among all the colours: a lane keeps the one it has when the limit is lowered.
    let colour = colourOf(claims, lane)
    if (colour !== undefined) {
      const held = claims[colour.name]
      // Two lanes of one name would install over each other.
      if (held.worktree !== worktree && isHeld(held)) {
        throw new Error(`"${lane}" has ${colour.name} from ${held.worktree}; give another name`)
      }
    } else {
      const allowed = COLOURS.slice(0, limit)
      colour = allowed.find(({ name }) => !isHeld(claims[name]))
      if (colour === undefined) {
        const holders = allowed.map(({ name }) => `  ${name}: ${claims[name].lane} (${claims[name].worktree})`)
        const advice = 'free one with scripts/try-app.mjs <lane> --release'
        throw new Error(`every try colour is taken:\n${holders.join('\n')}\n${advice}`)
      }
      const earlier = claims[colour.name]?.lane
      if (earlier) console.log(`taking over ${colour.name} from "${earlier}", whose worktree is gone`)
    }
    // The rest stays: the app of this colour is still on the device, with its database.
    claims[colour.name] = { ...claims[colour.name], lane, worktree }
    return colour
  }, signal)
}

// Resolves with the colour, or with null for a lane that has none. `from` is what `worktreeOf` gave, the
// worktree the caller holds: in another one, the lane can be building. `clean` removes what the lane leaves
// behind, before another run can claim a colour for it and make it again.
export const releaseColour = (lane, { from, clean = () => {}, signal }) =>
  changeClaims((claims) => {
    const colour = colourOf(claims, lane)
    if (claims[colour?.name]?.worktree !== from) {
      throw new Error(`"${lane}" has moved to another worktree; run this again`)
    }
    clean()
    if (colour === undefined) return null
    claims[colour.name] = { ...claims[colour.name], lane: null, worktree: null }
    return colour
  }, signal)

// Takes no signal: the app is on the device, whatever the run was told since.
export async function recordInstall({ colour, commit, migrations }) {
  // Kept under any other key, the next build would find no migrations and be let through.
  if (!COLOURS.some(({ name }) => name === colour)) throw new Error(`no try colour is named "${colour}"`)
  await changeClaims((claims) => {
    // Kept even if the colour was released during the build: the app is on the device now.
    claims[colour] = {
      lane: null,
      worktree: null,
      ...claims[colour],
      commit,
      installedAt: new Date().toISOString(),
      migrations,
    }
  })
}
