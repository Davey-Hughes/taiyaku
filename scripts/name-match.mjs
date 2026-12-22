// The matching behind the names-and-paths check: it finds a name however the text around it is
// escaped.
import { isUtf8 } from 'node:buffer'
import { ENTITIES } from './name-entities.mjs'

// --- escapes -----------------------------------------------------------------

const HTML = /&(?:#([0-9]+)|#[xX]([0-9A-Fa-f]+)|([A-Za-z][0-9A-Za-z]*));?/g
const STRING = /((?:\\u[0-9A-Fa-f]{4})+)|\\u\{([0-9A-Fa-f]{1,6})\}|\\x([0-9A-Fa-f]{2})|\\([0-7]{3})|\\([^\n])/gu
const URL_BYTES = /(?:%[0-9A-Fa-f]{2})+/g

// Text escaped deeper than this keeps its remaining layers, which bounds the work on any input.
const MAX_ROUNDS = 5

// HTML reads a reference to 0x80-0x9F as the windows-1252 character at that byte.
const CP1252 =
  '\u{20ac}\x81\u{201a}\u{192}\u{201e}\u{2026}\u{2020}\u{2021}\u{2c6}\u{2030}\u{160}\u{2039}\u{152}\x8d\u{17d}\x8f' +
  '\x90\u{2018}\u{2019}\u{201c}\u{201d}\u{2022}\u{2013}\u{2014}\u{2dc}\u{2122}\u{161}\u{203a}\u{153}\x9d\u{17e}\u{178}'

// No entity name is longer, so a long run of letters after an ampersand costs no more than this.
const LONGEST_NAME = Math.max(...Object.keys(ENTITIES).map((name) => name.length))

function numericReference(code) {
  if (code === 0 || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) return '\u{fffd}'
  if (code >= 0x80 && code <= 0x9f) return CP1252[code - 0x80]
  const dropped =
    (code < 0x20 && ![0x09, 0x0a, 0x0c, 0x0d].includes(code)) ||
    code === 0x7f ||
    (code >= 0xfdd0 && code <= 0xfdef) ||
    (code & 0xfffe) === 0xfffe
  return dropped ? '' : String.fromCodePoint(code)
}

// HTML also accepts some names with no semicolon, whatever letters follow, and takes the longest.
function namedReference(written) {
  const name = written.slice(1)
  for (let length = Math.min(name.length, LONGEST_NAME); length > 1; length--) {
    const prefix = name.slice(0, length)
    if (Object.hasOwn(ENTITIES, prefix)) return ENTITIES[prefix] + name.slice(length)
  }
  return written
}

function decodeHtml(written, decimal, hex, name) {
  if (name) return namedReference(written)
  return numericReference(decimal ? Number.parseInt(decimal, 10) : Number.parseInt(hex, 16))
}

function decodeString(_, units, point, byte, octal, letter) {
  // A whole run at once, so that a surrogate pair becomes its one character.
  if (units) {
    const codes = units.match(/[0-9A-Fa-f]{4}/g).map((unit) => Number.parseInt(unit, 16))
    return codes.map((code) => String.fromCharCode(code)).join('').toWellFormed()
  }
  if (letter) return 'abefnrtv'.includes(letter) ? ' ' : letter
  const code = octal ? Number.parseInt(octal, 8) : Number.parseInt(point ?? byte, 16)
  return code <= 0x10ffff ? String.fromCodePoint(code) : ' '
}

function decodeUrl(written) {
  return Buffer.from(written.replaceAll('%', ''), 'hex').toString('utf8')
}

const DECODERS = [
  [HTML, decodeHtml],
  [STRING, decodeString],
  [URL_BYTES, decodeUrl],
]

// Undoes HTML, string and URL escapes, nested ones too. A decoded line break becomes a space, so
// that every line keeps its number.
export function unescape(text) {
  for (let round = 0; round < MAX_ROUNDS; round++) {
    let plain = text
    for (const [escape, decode] of DECODERS) {
      plain = plain.replace(escape, (...match) => decode(...match).replaceAll('\n', ' '))
    }
    if (plain === text) break
    text = plain
  }
  return text
}

// --- names -------------------------------------------------------------------

// A name this short turns up inside ordinary words, so it counts only as a whole word.
const SHORT = 5

// Where a word starts or ends: beside anything but an ASCII letter or digit, where letters and
// digits meet, and at the capital that starts a new word in an identifier.
const EDGE =
  '(?:(?<![0-9A-Za-z])|(?![0-9A-Za-z])|(?<=[A-Za-z])(?=[0-9])|(?<=[0-9])(?=[A-Za-z])' +
  '|(?-i:(?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])))'

// What may stand between two characters of a name. Case is left out of it, since folding makes the
// combining mark U+0345 a letter.
const GAP = '(?-i:[^\\p{L}\\p{N}]*)'

// Random bytes would hold a short name with gaps in it. UTF-16 has a NUL beside each letter.
const GAP_IN_BYTES = '\\0?'

// Names a row of the list by its index and never quotes it, since CI's log shows this message.
export class MatchError extends Error {
  constructor(row, problem) {
    super(`${row}: ${problem}`)
    // What is wrong with the row, for a caller that has its own way to name it.
    this.problem = problem
  }
}

// A name's letters and digits, by which it is looked for whatever its case and separators.
export function keyOf(find) {
  return find.toLowerCase().replace(/[^\p{L}\p{N}]/gu, '')
}

function looseName(find, name) {
  const key = keyOf(find)
  if (!/^[0-9a-z]+$/.test(key)) {
    throw new MatchError(`name row ${name}`, 'a loose name needs letters or digits, and only ASCII ones')
  }
  const edge = key.length <= SHORT ? EDGE : ''
  const joined = (gap) => new RegExp(edge + [...key].join(gap) + edge, 'giv')
  return { key, name, inText: joined(GAP), inBytes: joined(edge ? GAP_IN_BYTES : GAP), allowed: [] }
}

// A digit past a dot makes a longer address, while a dot alone may end a sentence.
function exactName(find, name) {
  if (!find) throw new MatchError(`name row ${name}`, 'an exact name is empty')
  const pattern = new RegExp(`(?<![0-9A-Za-z]|[0-9]\\.)${RegExp.escape(find)}(?![0-9A-Za-z]|\\.[0-9])`, 'gv')
  return { find, name, pattern }
}

function allowedPattern({ pattern, flags }, row) {
  try {
    return new RegExp(pattern, `gv${flags}`)
  } catch {
    // The engine's own error quotes the pattern, so it is not passed on as a cause.
    throw new MatchError(`allow row ${row}`, 'the pattern or its flags do not compile')
  }
}

export function compile({ names, allows }) {
  const loose = new Map()
  const exact = []
  for (const [row, { find, mode }] of names.entries()) {
    if (mode === 'exact') {
      exact.push(exactName(find, row))
    } else {
      const name = looseName(find, row)
      if (!loose.has(name.key)) loose.set(name.key, name)
    }
  }
  for (const [row, allow] of allows.entries()) {
    const pattern = allowedPattern(allow, row)
    loose.get(keyOf(allow.find))?.allowed.push(pattern)
  }
  return { loose: [...loose.values()], exact }
}

// The places a loose name matches, but for those that one match of an allowed pattern spans whole.
function looseMatches(view, pattern, allowed) {
  const matches = [...view.matchAll(pattern)]
  if (matches.length === 0) return matches
  const spans = allowed.flatMap((allow) => [...view.matchAll(allow)])
  const end = (match) => match.index + match[0].length
  return matches.filter((match) => !spans.some((span) => span.index <= match.index && end(match) <= end(span)))
}

function* nameMatches(view, isText, { loose, exact }) {
  // Folded once for all the names, which is far faster than running each one's pattern.
  const folded = view.replace(/[^0-9A-Za-z]+/g, '').toLowerCase()
  for (const { key, name, inText, inBytes, allowed } of loose) {
    if (!folded.includes(key)) continue
    for (const { index, 0: matched } of looseMatches(view, isText ? inText : inBytes, allowed)) {
      yield { index, rule: 'name', name, matched }
    }
  }
  for (const { find, name, pattern } of exact) {
    if (!view.includes(find)) continue
    for (const { index, 0: matched } of view.matchAll(pattern)) yield { index, rule: 'name', name, matched }
  }
}

// --- the fixed rules ---------------------------------------------------------

// Where a user's name may follow.
const HOMES = [
  // Further down a path or a URL, a directory called home is an ordinary one, so these count at the
  // start of a path, or under a directory that holds homes. A disk's name may have spaces in it. A
  // hyphen (${DIR:-/x}) or a compiler's flag (-I/x) may stand straight before the path.
  '(?<![\\p{L}\\p{N}._~])(?:(?<!-)-[A-Za-z])?' +
    '(?:(?:/var|/export)?/home|(?:/mnt/[^/\\n]+|/[A-Za-z]|/Volumes/[^/\\n]+|/System/Volumes/Data)?/Users)/',
  // Each program that quotes a path may double its backslashes again.
  '[A-Za-z]:\\\\+(?i:Users)\\\\+',
  // An agent names a project's directory by its path, with hyphens for the slashes. After a letter or
  // a hyphen this is an ordinary word (take-home-pay) or a CSS variable.
  '(?<project>(?<![\\p{L}\\p{N}-])-(?:home|Users)-)',
]
// Marks too, or a name that starts with a placeholder's letters would end at its first accent.
const USER = '[\\p{L}\\p{M}\\p{N}_-]+'
const HOME = new RegExp(`(?:${HOMES.join('|')})(?<name>${USER}(?:\\.${USER})*)`, 'gu')

// The users that stand for anyone in this repository's docs and tests.
const PLACEHOLDERS = new Set(['alice', 'someone', 'x', 'me', 'taiyaku', 'cirunner'])

// The last character of the label is enough: a pattern for the whole host name takes quadratic time
// on a long dotted run.
const TAILNET = /[A-Za-z0-9-]\.ts\.net(?![A-Za-z0-9-])/gi

function* fixedMatches(view) {
  for (const { index, groups } of view.matchAll(HOME)) {
    const { project, name } = groups
    // What follows the user there is the rest of the path.
    const user = project ? name.split('-', 1)[0] : name
    if (!PLACEHOLDERS.has(user)) yield { index, rule: 'home' }
  }
  for (const { index } of view.matchAll(TAILNET)) yield { index, rule: 'tailnet' }
}

// --- one text ----------------------------------------------------------------

// Reads on from the last place asked about, as a pattern's matches come in order.
function lineCounter(view) {
  let line = 1
  let at = 0
  return (index) => {
    if (index < at) [line, at] = [1, 0]
    for (; at < index; at++) if (view[at] === '\n') line++
    return line
  }
}

// The hits in one file or message, by line. Each name and rule counts once a line.
export function findHits(data, compiled) {
  const bytes = Buffer.from(data.buffer, data.byteOffset, data.byteLength)
  const isText = isUtf8(bytes) && !bytes.includes(0)
  const text = bytes.toString('utf8')
  const hits = new Map()
  const collect = (view, matches) => {
    const lineOf = lineCounter(view)
    for (const { index, ...match } of matches) {
      const hit = { line: lineOf(index), ...match }
      const key = `${hit.line} ${hit.rule} ${hit.name}`
      if (!hits.has(key)) hits.set(key, hit)
    }
  }
  for (const view of /[%\\&]/.test(text) ? [text, unescape(text)] : [text]) {
    collect(view, nameMatches(view, isText, compiled))
    collect(view, fixedMatches(view))
  }
  return [...hits.values()].sort((a, b) => a.line - b.line)
}
