#!/usr/bin/env node
// The names-and-paths check's list: its format, its build from the files it comes from, its digest
// and its upload as the forge secret NAME_LIST. The names must reach no log, so no message here
// quotes a row, only the file and the line it is on.
//
//   node scripts/name-list.mjs build --table <tsv> --allowed <tsv>... [--extras <tsv>] --out <file>
//   node scripts/name-list.mjs digest <file>
//   FORGE_URL=... FORGEJO_REPOSITORY=<owner>/<name> FORGEJO_TOKEN=... node scripts/name-list.mjs push <file>
//   node --test scripts/name-list.test.mjs
//
// Each allowed file has an --allowed of its own. Exits 2 on any error.
import { isUtf8 } from 'node:buffer'
import { createHash } from 'node:crypto'
import { closeSync, fchmodSync, openSync, readFileSync, writeFileSync } from 'node:fs'
import { parseArgs } from 'node:util'
import { compile, keyOf, MatchError } from './name-match.mjs'

// The messages of this class alone are safe to print.
export class ListError extends Error {}

// Puts a row's place in front of what is wrong with the row.
function at(where, check) {
  try {
    return check()
  } catch (error) {
    if (error instanceof MatchError) throw new ListError(`${where}: ${error.problem}`)
    if (error instanceof ListError) throw new ListError(`${where}: ${error.message}`)
    throw error
  }
}

// --- rows --------------------------------------------------------------------

// The lines that hold fields, each with its place.
function readLines(text, label) {
  const lines = text.split('\n').map((line, index) => ({
    where: `${label}, line ${index + 1}`,
    line: line.replace(/\r$/, ''),
  }))
  return lines
    .filter(({ line }) => line !== '' && !line.startsWith('#'))
    .map(({ where, line }) => {
      const fields = line.split('\t')
      // A log would act on one in a category or an alias, and a carriage return that ends a row would
      // be lost with the line's end.
      if (fields.some((field) => /\p{Cc}/u.test(field))) {
        throw new ListError(`${where}: a field holds a control character`)
      }
      return { where, fields }
    })
}

function toRow({ where, fields }, columns) {
  if (fields.length !== columns.length) {
    throw new ListError(`${where}: expected ${columns.length} fields, found ${fields.length}`)
  }
  return Object.fromEntries(columns.map((column, index) => [column, fields[index]]))
}

// The rows of an input file, whose first line of fields names its columns.
function readTable(text, label, columns) {
  const [header, ...lines] = readLines(text, label)
  if (header?.fields.join('\t') !== columns.join('\t')) {
    throw new ListError(`${header?.where ?? `${label}, line 1`}: expected the header ${columns.join(', ')}`)
  }
  return lines.map((line) => ({ where: line.where, row: toRow(line, columns) }))
}

// --- the list ----------------------------------------------------------------

const FORMAT = '# name list, format 1'
const COLUMNS = {
  name: ['kind', 'find', 'mode', 'category', 'alias'],
  allow: ['kind', 'find', 'pattern', 'flags', 'reason'],
}

function requireNames(names, label) {
  if (names.length === 0) throw new ListError(`${label}, line 1: no row holds a name, so any text would pass`)
}

function requireReason({ where, row }) {
  if (row.reason.trim() === '') throw new ListError(`${where}: no reason is given`)
}

const looseKeys = (names) => new Set(names.filter(({ row }) => row.mode === 'loose').map(({ row }) => keyOf(row.find)))

// Reading and building both end here, so a list that was built can always be read back.
function checkedList(names, allows) {
  const places = new Map()
  for (const { where, row } of names) {
    if (row.mode !== 'loose' && row.mode !== 'exact') {
      throw new ListError(`${where}: the mode is neither loose nor exact`)
    }
    at(where, () => compile({ names: [row], allows: [] }))
    if (places.has(row.find)) throw new ListError(`${where}: the same find as ${places.get(row.find)}`)
    places.set(row.find, where)
  }
  const keys = looseKeys(names)
  for (const { where, row } of allows) {
    requireReason({ where, row })
    at(where, () => compile({ names: [], allows: [row] }))
    if (!keys.has(keyOf(row.find))) throw new ListError(`${where}: no loose name has the key of this find`)
  }
  return { names: names.map(({ row }) => row), allows: allows.map(({ row }) => row) }
}

export function parseList(text) {
  const label = 'name list'
  if (text.split(/\r?\n/, 1)[0] !== FORMAT) throw new ListError(`${label}, line 1: expected "${FORMAT}"`)
  const read = { name: [], allow: [] }
  for (const line of readLines(text, label)) {
    const [kind] = line.fields
    if (!Object.hasOwn(COLUMNS, kind)) throw new ListError(`${line.where}: neither a name nor an allow row`)
    const { kind: _, ...row } = toRow(line, COLUMNS[kind])
    read[kind].push({ where: line.where, row })
  }
  requireNames(read.name, label)
  return checkedList(read.name, read.allow)
}

export function formatList({ names, allows }) {
  const lines = [
    ...names.map((row) => ({ kind: 'name', ...row })),
    ...allows.map((row) => ({ kind: 'allow', ...row })),
  ].map((row) => COLUMNS[row.kind].map((column) => row[column]).join('\t'))
  return [FORMAT, ...lines].join('\n') + '\n'
}

// The same for the local file and the forge's copy, whatever a web form did to the line ends.
export function digestLine(text) {
  const list = parseList(text)
  // Compiled, the case forms of a name are one name.
  const { loose, exact } = compile(list)
  const plain = text.replaceAll('\r\n', '\n').replace(/\n*$/, '\n')
  const digest = createHash('sha256').update(plain).digest('hex').slice(0, 12)
  return `name list: sha256 ${digest}, ${loose.length + exact.length} names, ${list.allows.length} allowed patterns`
}

// --- patterns ----------------------------------------------------------------

// Python's classes read text as Unicode, where JavaScript's read ASCII alone.
const WORD = '[\\p{L}\\p{N}_]'
const ESCAPES = {
  w: WORD,
  W: '[^\\p{L}\\p{N}_]',
  d: '\\p{Nd}',
  D: '\\P{Nd}',
  s: '\\s',
  S: '\\S',
  n: '\\n',
  t: '\\t',
}
const ESCAPES_OUTSIDE = {
  ...ESCAPES,
  b: `(?:(?<=${WORD})(?!${WORD})|(?<!${WORD})(?=${WORD}))`,
  B: `(?:(?<=${WORD})(?=${WORD})|(?<!${WORD})(?!${WORD}))`,
}
// Python's dot stops only at a line feed, and its end may stand before a last one.
const BARE = { '.': '[^\\n]', $: '(?=\\n?$)' }

// The punctuation that JavaScript escapes. Doubled in a class, some of it is an operator.
const SPECIAL = '$()*+./?[\\]^{|}'
const SPECIAL_IN_CLASS = `${SPECIAL}!#%&,-:;<=>@\`~`

// A class with its members, of which the first may be a closing bracket; an escape; and what
// Python reads differently or JavaScript does not have.
const SYNTAX = /\[(\^|(?!\^))((?:\\.|[^\\])(?:\\.|[^\\\]])*)\]|\\(.)|\(\?(?![:=!]|<[=!])|[.$[]/gsu
const MEMBER = /(\\.|[^\\])(?:-(\\.|[^\\]))?/gsu

function literal(character, special) {
  return special.includes(character) ? `\\${character}` : character
}

function translateEscape(character, escapes, special) {
  if (Object.hasOwn(escapes, character)) return escapes[character]
  if (/[0-9A-Za-z]/.test(character)) throw new ListError('the pattern has an escape that is not carried over')
  return literal(character, special)
}

function translateMember(member) {
  return member.length > 1 && member.startsWith('\\')
    ? translateEscape(member.slice(1), ESCAPES, SPECIAL_IN_CLASS)
    : literal(member, SPECIAL_IN_CLASS)
}

function translateSyntax(syntax, negation, members, escaped) {
  if (members) {
    const translated = members.replace(MEMBER, (_, from, to) =>
      to ? `${translateMember(from)}-${translateMember(to)}` : translateMember(from),
    )
    return `[${negation}${translated}]`
  }
  if (escaped) return translateEscape(escaped, ESCAPES_OUTSIDE, SPECIAL)
  if (syntax === '[') throw new ListError('the pattern has a character class with no end')
  if (syntax === '(?') throw new ListError('the pattern has a kind of group that is not carried over')
  return BARE[syntax]
}

// A Python pattern as JavaScript's v flag reads it. Syntax with no counterpart here is refused, as
// a guess could allow a name.
export function translatePattern(python) {
  const caseless = python.startsWith('(?i)')
  const flags = caseless ? 'i' : ''
  const pattern = python.slice(caseless ? 4 : 0).replace(SYNTAX, translateSyntax)
  try {
    new RegExp(pattern, `v${flags}`)
  } catch {
    throw new ListError('JavaScript does not compile the pattern')
  }
  return { pattern, flags }
}

// --- the build ---------------------------------------------------------------

const TABLE = ['find', 'replace', 'scope', 'category', 'note']
const ALLOWED = ['find', 'pattern', 'reason']
const EXTRAS = ['find', 'mode', 'category', 'note']
const CATEGORIES = ['site', 'site-file', 'group', 'machine']

export function buildList({ table, allowed, extras }) {
  const names = []
  for (const { where, row } of readTable(table, 'table', TABLE)) {
    const { find, replace: alias, scope, category } = row
    if (scope !== 'all' || !CATEGORIES.includes(category)) continue
    names.push({ where, row: { find, mode: 'loose', category, alias } })
  }
  // Before the extras, which would hide a table that has gone wrong.
  requireNames(names, 'table')
  if (extras !== undefined) {
    for (const { where, row } of readTable(extras, 'extras', EXTRAS)) {
      const { find, mode, category } = row
      names.push({ where, row: { find, mode, category, alias: '' } })
    }
  }
  const keys = looseKeys(names)
  const allows = []
  for (const [index, text] of allowed.entries()) {
    for (const { where, row } of readTable(text, `allowed file ${index + 1}`, ALLOWED)) {
      const { find, pattern, reason } = row
      requireReason({ where, row })
      const translated = at(where, () => translatePattern(pattern))
      if (keys.has(keyOf(find))) allows.push({ where, row: { find, ...translated, reason } })
    }
  }
  return checkedList(names, allows)
}

// --- the upload --------------------------------------------------------------

// The forge's address and this repository's name on it, as scripts/forge-commit-message.mjs reads them,
// which says why neither has a default.
export function forgeRepository({ FORGE_URL, FORGEJO_SERVER_URL, FORGEJO_REPOSITORY } = process.env) {
  const forge = FORGE_URL || FORGEJO_SERVER_URL
  if (!forge) {
    throw new ListError('no forge to ask: set FORGE_URL to its address, or FORGEJO_SERVER_URL as a runner does')
  }
  if (!FORGEJO_REPOSITORY) {
    throw new ListError('no repository to ask about: set FORGEJO_REPOSITORY to its owner/name')
  }
  return { forge: forge.replace(/\/+$/, ''), repo: FORGEJO_REPOSITORY }
}

export async function pushList(text, { forge, repo, token }) {
  parseList(text)
  let res
  try {
    res = await fetch(`${forge}/api/v1/repos/${repo}/actions/secrets/NAME_LIST`, {
      method: 'PUT',
      headers: { Authorization: `token ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ data: text }),
      // A redirect would send the list on to another address.
      redirect: 'error',
      signal: AbortSignal.timeout(30_000),
    })
  } catch {
    // The error for a token that no header can hold quotes the token.
    throw new ListError('the upload got no usable answer: check the forge address, the token and the connection')
  }
  // Left unread, a body that does not end would keep the process alive.
  await res.body?.cancel()
  if (!res.ok) throw new ListError(`the forge did not take the list: HTTP ${res.status}`)
}

// --- the command -------------------------------------------------------------

const USAGE = `usage: name-list.mjs build --table <tsv> --allowed <tsv>... [--extras <tsv>] --out <file>
       name-list.mjs digest <file>
       name-list.mjs push <file>`

function onFile(path, action) {
  try {
    return action()
  } catch (error) {
    throw new ListError(`${path}: ${error.code}`)
  }
}

function readText(path) {
  const bytes = onFile(path, () => readFileSync(path))
  if (!isUtf8(bytes)) throw new ListError(`${path}: not UTF-8`)
  return bytes.toString('utf8')
}

function writeForOwner(path, text) {
  onFile(path, () => {
    const file = openSync(path, 'w', 0o600)
    try {
      // The mode given to open does not change a file that exists.
      fchmodSync(file, 0o600)
      writeFileSync(file, text)
    } finally {
      closeSync(file)
    }
  })
}

function buildOptions(args) {
  const one = { type: 'string' }
  const options = { table: one, allowed: { type: 'string', multiple: true }, extras: one, out: one }
  try {
    const { values } = parseArgs({ args, options })
    if (values.table && values.allowed && values.out) return values
  } catch {
    // An argument it does not know gets the usage too.
  }
  throw new ListError(USAGE)
}

function build(args) {
  const { table, allowed, extras, out } = buildOptions(args)
  const list = buildList({
    table: readText(table),
    allowed: allowed.map(readText),
    extras: extras === undefined ? undefined : readText(extras),
  })
  writeForOwner(out, formatList(list))
}

async function push(text) {
  const token = process.env.FORGEJO_TOKEN
  if (!token) throw new ListError('FORGEJO_TOKEN is not set')
  await pushList(text, { ...forgeRepository(), token })
}

async function main([command, ...args]) {
  if (command === 'build') return build(args)
  if (!['digest', 'push'].includes(command) || args.length !== 1) throw new ListError(USAGE)
  const text = readText(args[0])
  if (command === 'push') await push(text)
  console.log(digestLine(text))
}

if (import.meta.main) {
  try {
    await main(process.argv.slice(2))
  } catch (error) {
    // Any other error may quote a row or a pattern in its message and its stack.
    console.error(error instanceof ListError ? error.message : `name-list.mjs failed: ${error?.name}`)
    process.exitCode = 2
  }
}
