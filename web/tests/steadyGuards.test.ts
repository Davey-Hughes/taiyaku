import { describe, expect, it } from 'vitest'
import pageReadsSource from '../src/pageReads.ts?raw'
import routeChunksSource from '../src/routeChunks.ts?raw'

/**
 * Static CI guards (`node` project) paired with the Chromium probe in
 * `tests/support/steady.ts` (`docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md` §5.1).
 */

interface PageReadSpec {
  readonly module: string
  readonly name: string
}

interface ModuleImport {
  readonly module: string
  readonly namespace?: string
  readonly named: ReadonlyArray<{
    readonly imported: string
    readonly local: string
  }>
}

const SRC_TSX = import.meta.glob<string>('./**/*.tsx', {
  base: '../src',
  query: '?raw',
  import: 'default',
  eager: true,
})

const TEST_SOURCES = import.meta.glob<string>('./**/*.{ts,tsx}', {
  query: '?raw',
  import: 'default',
  eager: true,
})

const ROUTE_SCREENS = [
  './About.tsx',
  './Account.tsx',
  './Backup.tsx',
  './Libraries.tsx',
  './Library.tsx',
  './Licence.tsx',
  './Proposals.tsx',
  './RuleEditor.tsx',
  './Series.tsx',
  './SplitEditions.tsx',
  './Users.tsx',
  './Shell.tsx',
] as const

const ALLOWED_DIRECT_READS: Record<string, readonly string[]> = {}

// `PageLoading`, `WaitWords`, and `VolumeLoadingPill` are the gated wait primitives.
// `NotePanel` keeps an inline label in the reader review title slot
// (`docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md` §5.1).
// `BookNotes` has the same words in the book reader's Notes panel, where a
// held wait would leave a panel just opened with nothing under its title.
const ALLOWED_LOADING_FILES = new Set([
  './settingsLayout.tsx',
  './WaitWords.tsx',
  './VolumeBoundaryBanner.tsx',
  './NotePanel.tsx',
  './BookNotes.tsx',
])

const ALLOWED_ACT_FILES = new Set([
  './support/browser-setup.ts',
  './support/act.ts',
  './support/act.test.tsx',
  './steadyGuards.test.ts',
])

const IDENT_RE = /[A-Za-z0-9_$]/
const WORD_RE = /[A-Za-z_$][A-Za-z0-9_$]*|\d[\w.]*/y
const REGEX_AFTER_WORDS = new Set([
  'return',
  'typeof',
  'instanceof',
  'in',
  'of',
  'new',
  'delete',
  'void',
  'throw',
  'case',
  'do',
  'else',
  'yield',
  'await',
])

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function opensRegexAfter(prev: string): boolean {
  if (prev === '' || prev === '=>') return true
  if (REGEX_AFTER_WORDS.has(prev)) return true
  return prev.length === 1 && !')]}<>'.includes(prev) && !IDENT_RE.test(prev)
}

function scanQuoted(source: string, start: number, quote: "'" | '"'): number {
  let i = start + 1
  while (i < source.length) {
    const ch = source[i]
    if (ch === quote) return i + 1
    if (ch === '\n') return i
    if (ch === '\\') {
      i += source[i + 1] === '\r' && source[i + 2] === '\n' ? 3 : 2
    } else {
      i += 1
    }
  }
  return source.length
}

function scanTemplateSegment(
  source: string,
  start: number,
): { end: number; openedExpr: boolean } {
  let i = start + 1
  while (i < source.length) {
    const ch = source[i]
    if (ch === '\\') {
      i += source[i + 1] === '\r' && source[i + 2] === '\n' ? 3 : 2
    } else if (ch === '`') {
      return { end: i + 1, openedExpr: false }
    } else if (ch === '$' && source[i + 1] === '{') {
      return { end: i + 2, openedExpr: true }
    } else {
      i += 1
    }
  }
  return { end: source.length, openedExpr: false }
}

function scanRegex(source: string, start: number): number {
  let i = start + 1
  let inClass = false
  while (i < source.length && source[i] !== '\n') {
    const ch = source[i]
    if (ch === '\\') {
      if (source[i + 1] === '\n' || source[i + 1] === '\r') break
      i += 2
      continue
    }
    if (ch === '[') inClass = true
    else if (ch === ']') inClass = false
    else if (ch === '/' && !inClass) {
      i += 1
      while (i < source.length && /[A-Za-z]/.test(source[i])) i += 1
      return i
    }
    i += 1
  }
  return i
}

/**
 * Advances past a quoted string or template literal segment starting at `i`
 * (or resuming from `}` of `${...}`), returning the next index or `undefined`.
 */
function advanceLiteral(
  source: string,
  i: number,
  braceDepth: number,
  templateDepths: number[],
): number | undefined {
  const ch = source[i]
  if (ch === "'" || ch === '"') return scanQuoted(source, i, ch)
  if (
    ch === '`' ||
    (ch === '}' &&
      templateDepths.length > 0 &&
      templateDepths.at(-1) === braceDepth)
  ) {
    if (ch === '}') templateDepths.pop()
    const { end, openedExpr } = scanTemplateSegment(source, i)
    if (openedExpr) templateDepths.push(braceDepth)
    return end
  }
  return undefined
}

/**
 * Strips `//` line and block comments while preserving string, template,
 * and regex literals (and keeping line breaks intact).
 */
function stripComments(source: string): string {
  const out: string[] = []
  let i = 0
  let copyFrom = 0
  let prev = ''
  let braceDepth = 0
  const templateDepths: number[] = []

  const flush = (end: number) => {
    if (end > copyFrom) out.push(source.slice(copyFrom, end))
  }

  while (i < source.length) {
    const ch = source[i]
    if (ch === '/' && source[i + 1] === '/') {
      flush(i)
      const nl = source.indexOf('\n', i + 2)
      i = nl < 0 ? source.length : nl
      copyFrom = i
      continue
    }
    if (ch === '/' && source[i + 1] === '*') {
      flush(i)
      const close = source.indexOf('*/', i + 2)
      const end = close < 0 ? source.length : close + 2
      const limit = close < 0 ? source.length : close
      let newlines = 0
      for (let k = i + 2; k < limit; k += 1) {
        if (source[k] === '\n') newlines += 1
      }
      out.push(newlines > 0 ? '\n'.repeat(newlines) : ' ')
      i = end
      copyFrom = i
      continue
    }
    const litEnd = advanceLiteral(source, i, braceDepth, templateDepths)
    if (litEnd !== undefined) {
      i = litEnd
      prev = 'str'
      continue
    }
    if (ch === '/' && opensRegexAfter(prev)) {
      i = scanRegex(source, i)
      prev = 'str'
      continue
    }
    if (ch === '=' && source[i + 1] === '>') {
      prev = '=>'
      i += 2
      continue
    }
    if (ch <= ' ' || /\s/.test(ch)) {
      i += 1
      continue
    }
    if (IDENT_RE.test(ch)) {
      WORD_RE.lastIndex = i
      const word = WORD_RE.exec(source)
      if (word !== null) {
        prev = word[0]
        i = WORD_RE.lastIndex
        continue
      }
    }
    if (ch === '{') braceDepth += 1
    else if (ch === '}') braceDepth = Math.max(0, braceDepth - 1)
    prev = ch
    i += 1
  }
  flush(source.length)
  return out.join('')
}

function skipWs(text: string, index: number): number {
  let i = index
  while (i < text.length && /\s/.test(text[i])) i += 1
  return i
}

function parseNamedSpecifiers(
  clause: string,
): Array<{ imported: string; local: string }> {
  const named: Array<{ imported: string; local: string }> = []
  for (const raw of clause.split(',')) {
    const part = raw.trim()
    if (part === '') continue
    if (/^type\s+(?!as\s+[\w$])[\w$]+/.test(part)) continue
    const match = /^([A-Za-z_$][\w$]*)(?:\s+as\s+([A-Za-z_$][\w$]*))?$/.exec(
      part,
    )
    if (match === null) continue
    named.push({
      imported: match[1],
      local: match[2] ?? match[1],
    })
  }
  return named
}

function parseModuleImports(code: string): ModuleImport[] {
  const imports: ModuleImport[] = []
  const stmtRe = /(?:^|[;\n}])\s*import\b/g
  for (const match of code.matchAll(stmtRe)) {
    let i = match.index + match[0].length
    const next = code[i]
    if (next === '.' || next === '(' || next === ':') continue
    i = skipWs(code, i)
    if (code[i] === "'" || code[i] === '"') continue

    if (/^type(?![\w$])\s*(?:[{*]|(?!from\b)[A-Za-z_$])/.test(code.slice(i))) {
      continue
    }

    let namespace: string | undefined
    let named: Array<{ imported: string; local: string }> = []

    const defMatch = /^([A-Za-z_$][\w$]*)/.exec(code.slice(i))
    if (
      defMatch !== null &&
      !(
        defMatch[1] === 'from' &&
        /^\s*['"]/.test(code.slice(i + defMatch[0].length))
      )
    ) {
      i = skipWs(code, i + defMatch[0].length)
      if (code[i] === ',') {
        i = skipWs(code, i + 1)
      }
    }

    if (code[i] === '*') {
      i = skipWs(code, i + 1)
      const nsMatch = /^as\s+([A-Za-z_$][\w$]*)/.exec(code.slice(i))
      if (nsMatch === null) continue
      namespace = nsMatch[1]
      i = skipWs(code, i + nsMatch[0].length)
    } else if (code[i] === '{') {
      const close = code.indexOf('}', i + 1)
      if (close < 0) continue
      const inner = code.slice(i + 1, close)
      if (/[;('"`.]/.test(inner)) continue
      named = parseNamedSpecifiers(inner)
      i = skipWs(code, close + 1)
    }

    const fromMatch = /^from\s*(['"])([^'"]+)\1/.exec(code.slice(i))
    if (fromMatch === null) continue

    imports.push({
      module: fromMatch[2].replace(/\.tsx?$/, ''),
      namespace,
      named,
    })
  }
  return imports
}

function readLoaderBodies(code: string): string[] {
  const bodies: string[] = []
  for (const match of code.matchAll(/(?<![.\w$])read\s*\(/g)) {
    let i = match.index + match[0].length
    let depth = 1
    let firstComma = -1
    let braceDepth = 0
    const templateDepths: number[] = []
    while (i < code.length && depth > 0) {
      const litEnd = advanceLiteral(code, i, braceDepth, templateDepths)
      if (litEnd !== undefined) {
        i = litEnd
        continue
      }
      const ch = code[i]
      if (ch === '{') braceDepth += 1
      else if (ch === '}') braceDepth = Math.max(0, braceDepth - 1)

      if (ch === '(' || ch === '[' || ch === '{') {
        depth += 1
      } else if (ch === ')' || ch === ']' || ch === '}') {
        depth -= 1
        if (depth === 0) break
      } else if (ch === ',' && depth === 1 && firstComma < 0) {
        firstComma = i
      }
      i += 1
    }
    if (depth === 0 && firstComma >= 0) {
      bodies.push(code.slice(firstComma + 1, i))
    }
  }
  return bodies
}

function extractPageReads(source: string): PageReadSpec[] {
  const code = stripComments(source)
  const loaderText = readLoaderBodies(code).join('\n')
  const imports = parseModuleImports(code).filter(
    (imp) => imp.module.startsWith('./') && imp.module !== './reads',
  )
  const seen = new Set<string>()
  const result: PageReadSpec[] = []
  for (const imp of imports) {
    for (const { imported, local } of imp.named) {
      if (!new RegExp(`\\b${escapeRegExp(local)}\\b`).test(loaderText)) continue
      const key = `${imp.module}:${imported}`
      if (seen.has(key)) continue
      seen.add(key)
      result.push({ module: imp.module, name: imported })
    }
  }
  return result
}

function stripQuotedStrings(code: string): string {
  const out: string[] = []
  let i = 0
  let copyFrom = 0
  while (i < code.length) {
    const ch = code[i]
    if (ch === "'" || ch === '"') {
      out.push(code.slice(copyFrom, i + 1), ch)
      i = scanQuoted(code, i, ch)
      copyFrom = i
      continue
    }
    i += 1
  }
  out.push(code.slice(copyFrom))
  return out.join('')
}

function findDirectClientReads(
  path: string,
  source: string,
  pageReads: readonly PageReadSpec[],
  allowlist: Record<string, readonly string[]> = ALLOWED_DIRECT_READS,
): string[] {
  const code = stripComments(source)
  const allowed = new Set(allowlist[path] ?? [])
  const readsByModule = new Map<string, Set<string>>()
  for (const entry of pageReads) {
    let set = readsByModule.get(entry.module)
    if (set === undefined) {
      set = new Set<string>()
      readsByModule.set(entry.module, set)
    }
    set.add(entry.name)
  }

  const violations: string[] = []
  for (const imp of parseModuleImports(code)) {
    const moduleReads = readsByModule.get(imp.module)
    if (moduleReads === undefined) continue
    for (const { imported } of imp.named) {
      const key = `${imp.module}:${imported}`
      if (moduleReads.has(imported) && !allowed.has(key)) {
        violations.push(`${path}: direct client read ${key}`)
      }
    }
    if (imp.namespace !== undefined) {
      for (const fn of moduleReads) {
        const key = `${imp.module}:${fn}`
        if (allowed.has(key)) continue
        const nsCall = new RegExp(
          `\\b${escapeRegExp(imp.namespace)}\\s*(?:\\?\\.|\\.)\\s*${escapeRegExp(fn)}\\b`,
        )
        if (nsCall.test(code)) {
          violations.push(
            `${path}: direct client read ${key} (via ${imp.namespace})`,
          )
        }
      }
    }
  }

  const withoutStrings = stripQuotedStrings(code)
  const fetchRe =
    /(?:(?<![.\w$])|\b(?:globalThis|window)\s*\.\s*)fetch\s*(?:<[^>]*>\s*)?\(/
  if (!allowed.has('fetch') && fetchRe.test(withoutStrings)) {
    violations.push(`${path}: bare fetch(`)
  }

  return violations
}

function lineNumberAt(text: string, index: number): number {
  let line = 1
  for (let i = 0; i < index; i += 1) {
    if (text[i] === '\n') line += 1
  }
  return line
}

function findUngatedLoading(
  path: string,
  source: string,
  allowlist: ReadonlySet<string> = ALLOWED_LOADING_FILES,
): string[] {
  if (allowlist.has(path)) return []
  const code = stripComments(source)
  const violations: string[] = []
  const loadingRe = /\bLoading\b[^"'`\n]*…/g
  for (const match of code.matchAll(loadingRe)) {
    const line = lineNumberAt(code, match.index)
    violations.push(`${path}:${line}: ${match[0].trim()}`)
  }
  return violations
}

function findRawActAssignments(
  path: string,
  source: string,
  allowlist: ReadonlySet<string> = ALLOWED_ACT_FILES,
): string[] {
  if (allowlist.has(path)) return []
  const code = stripComments(source)
  const violations: string[] = []
  const actAssignRe =
    /(?:\bIS_REACT_ACT_ENVIRONMENT\b|\['IS_REACT_ACT_ENVIRONMENT'\]|\["IS_REACT_ACT_ENVIRONMENT"\])\s*=(?!=)/g
  for (const match of code.matchAll(actAssignRe)) {
    const line = lineNumberAt(code, match.index)
    violations.push(`${path}:${line}: ${match[0].trim()}`)
  }
  return violations
}

function skipGenericArgs(code: string, start: number): number {
  let i = start + 1
  let angleDepth = 1
  let braceDepth = 0
  const templateDepths: number[] = []
  while (i < code.length && angleDepth > 0) {
    const litEnd = advanceLiteral(code, i, braceDepth, templateDepths)
    if (litEnd !== undefined) {
      i = litEnd
      continue
    }
    const ch = code[i]
    if (ch === '=' && code[i + 1] === '>') {
      i += 2
      continue
    }
    if (ch === '{') braceDepth += 1
    else if (ch === '}') braceDepth = Math.max(0, braceDepth - 1)
    if (ch === '<') angleDepth += 1
    else if (ch === '>') angleDepth -= 1
    i += 1
  }
  return angleDepth === 0 ? i : -1
}

function parseCallArgs(code: string, openParen: number): string[] | undefined {
  const args: string[] = []
  let i = openParen + 1
  let argStart = i
  let depth = 1
  let braceDepth = 0
  const templateDepths: number[] = []
  let prev = '('
  while (i < code.length && depth > 0) {
    const litEnd = advanceLiteral(code, i, braceDepth, templateDepths)
    if (litEnd !== undefined) {
      i = litEnd
      prev = 'str'
      continue
    }
    const ch = code[i]
    if (ch === '/' && opensRegexAfter(prev)) {
      i = scanRegex(code, i)
      prev = 'str'
      continue
    }
    if (ch === '=' && code[i + 1] === '>') {
      prev = '=>'
      i += 2
      continue
    }
    if (ch === '{') braceDepth += 1
    else if (ch === '}') braceDepth = Math.max(0, braceDepth - 1)

    if (ch === '(' || ch === '[' || ch === '{') {
      depth += 1
    } else if (ch === ')' || ch === ']' || ch === '}') {
      depth -= 1
      if (depth === 0) {
        args.push(code.slice(argStart, i).trim())
        break
      }
    } else if (ch === ',' && depth === 1) {
      args.push(code.slice(argStart, i).trim())
      argStart = i + 1
    }

    if (IDENT_RE.test(ch)) {
      WORD_RE.lastIndex = i
      const word = WORD_RE.exec(code)
      if (word !== null) {
        prev = word[0]
        i = WORD_RE.lastIndex
        continue
      }
    }
    if (!(ch <= ' ' || /\s/.test(ch))) prev = ch
    i += 1
  }
  return depth === 0 ? args : undefined
}

function findMissingChunkGrounds(
  path: string,
  source: string,
): { checked: number; violations: string[] } {
  const code = stripComments(source)
  let checked = 0
  const violations: string[] = []
  let i = 0
  let prev = ''
  let braceDepth = 0
  const templateDepths: number[] = []

  while (i < code.length) {
    const litEnd = advanceLiteral(code, i, braceDepth, templateDepths)
    if (litEnd !== undefined) {
      i = litEnd
      prev = 'str'
      continue
    }
    const ch = code[i]
    if (ch === '/' && opensRegexAfter(prev)) {
      i = scanRegex(code, i)
      prev = 'str'
      continue
    }
    if (ch === '=' && code[i + 1] === '>') {
      prev = '=>'
      i += 2
      continue
    }
    if (ch <= ' ' || /\s/.test(ch)) {
      i += 1
      continue
    }
    if (IDENT_RE.test(ch)) {
      WORD_RE.lastIndex = i
      const word = WORD_RE.exec(code)
      if (word !== null) {
        if (word[0] === 'chunk' && prev !== '.' && prev !== 'function') {
          let j = skipWs(code, WORD_RE.lastIndex)
          if (code[j] === '<') {
            j = skipGenericArgs(code, j)
            if (j >= 0) j = skipWs(code, j)
          }
          if (j >= 0 && code[j] === '(') {
            const args = parseCallArgs(code, j)
            if (args !== undefined) {
              checked += 1
              if (args.length > 0 && args.at(-1) === '') args.pop()
              if (args.length !== 3 || args.some((arg) => arg === '')) {
                const line = lineNumberAt(code, i)
                violations.push(
                  `${path}:${line}: chunk(...) call without 3 explicit arguments`,
                )
              }
            }
          }
        }
        prev = word[0]
        i = WORD_RE.lastIndex
        continue
      }
    }
    if (ch === '{') braceDepth += 1
    else if (ch === '}') braceDepth = Math.max(0, braceDepth - 1)
    prev = ch
    i += 1
  }
  return { checked, violations }
}

describe('steady guards', () => {
  const pageReads = extractPageReads(pageReadsSource)

  it('loads route sources and test sources as non-empty text', () => {
    for (const screen of ROUTE_SCREENS) {
      expect(SRC_TSX[screen]?.trim().length ?? 0).toBeGreaterThan(0)
    }
    const tsxEntries = Object.entries(SRC_TSX)
    expect(tsxEntries.length).toBeGreaterThanOrEqual(ROUTE_SCREENS.length)
    expect(
      tsxEntries.filter(([, text]) => text.trim() === '').map(([p]) => p),
    ).toEqual([])

    const testEntries = Object.entries(TEST_SOURCES)
    expect(testEntries.length).toBeGreaterThanOrEqual(50)
    expect(
      testEntries.filter(([, text]) => text.trim() === '').map(([p]) => p),
    ).toEqual([])

    expect(pageReads).toContainEqual({ module: './users', name: 'listUsers' })
    expect(pageReads).toContainEqual({
      module: './curation',
      name: 'listProposals',
    })
    expect(pageReads).toContainEqual({ module: './library', name: 'grid' })
    expect(pageReads.map((entry) => entry.name)).not.toContain('libraryParam')
    expect(pageReads.map((entry) => entry.name)).not.toContain('narrowedTo')
    expect(pageReads.map((entry) => entry.name)).not.toContain(
      'progressSavedWithin',
    )
    expect(pageReads.map((entry) => entry.name)).not.toContain(
      'clearBookPreload',
    )
  })

  it('stripComments removes comments while preserving strings, templates, regexes, and escapes', () => {
    const sample = [
      "// top comment with 'Loading…' and IS_REACT_ACT_ENVIRONMENT = false",
      "const a = 'https://example.com/path // not a comment'",
      'const b = "escaped \\" quote /* also not a comment */"',
      "const c = 'escaped backslash \\\\' // trailing comment",
      'const d = `url https://host/$' + '{/* inner */ id}`',
      'const e = /https:\\/\\/[^"\'\\n]/ // regex with quotes',
      '/** JSDoc Loading…\n * IS_REACT_ACT_ENVIRONMENT = true\n */',
      "const f = <div>You're safe</div>",
      'const g = 10 / 2 // division before comment',
    ].join('\n')

    const stripped = stripComments(sample)
    expect(stripped).toContain("'https://example.com/path // not a comment'")
    expect(stripped).toContain('"escaped \\" quote /* also not a comment */"')
    expect(stripped).toContain("'escaped backslash \\\\'")
    expect(stripped).toContain('`url https://host/$' + '{  id}`')
    expect(stripped).toContain('/https:\\/\\/[^"\'\\n]/')
    expect(stripped).toContain('const g = 10 / 2')
    expect(stripped).not.toContain('top comment')
    expect(stripped).not.toContain('trailing comment')
    expect(stripped).not.toContain('regex with quotes')
    expect(stripped).not.toContain('JSDoc')
    expect(stripped).not.toContain('division before comment')
    expect(stripped).not.toContain('IS_REACT_ACT_ENVIRONMENT')
    expect(stripped).not.toContain('Loading…')
  })

  it('Guard 1 flags named, aliased, namespace reads and bare fetch(, while passing types and writes', () => {
    expect(
      findDirectClientReads(
        './Probe.tsx',
        "import { listUsers } from './users'",
        pageReads,
        {},
      ),
    ).toEqual(['./Probe.tsx: direct client read ./users:listUsers'])

    expect(
      findDirectClientReads(
        './Probe.tsx',
        "import DefaultUser, { listUsers } from './users'",
        pageReads,
        {},
      ),
    ).toEqual(['./Probe.tsx: direct client read ./users:listUsers'])

    expect(
      findDirectClientReads(
        './Probe.tsx',
        "import { listProposals as fetchInbox } from './curation'",
        pageReads,
        {},
      ),
    ).toEqual(['./Probe.tsx: direct client read ./curation:listProposals'])

    expect(
      findDirectClientReads(
        './Probe.tsx',
        "import * as curation from './curation'\nuseEffect(() => { void curation.listProposals({ state: 'open' }) }, [])",
        pageReads,
        {},
      ),
    ).toEqual([
      './Probe.tsx: direct client read ./curation:listProposals (via curation)',
    ])

    expect(
      findDirectClientReads(
        './Probe.tsx',
        "useEffect(() => { void fetch('/api/library/users') }, [])",
        pageReads,
        {},
      ),
    ).toEqual(['./Probe.tsx: bare fetch('])

    expect(
      findDirectClientReads(
        './Probe.tsx',
        [
          "import type { User } from './users'",
          "import type * as curation from './curation'",
          "import { type Foo, createUser } from './users'",
          "import { type listUsers, updateUser } from './users'",
          "import { createUser as listUsers } from './users'",
          "import * as users from './users'",
          'type U = users.User',
          'void users.createUser({ username: "a" })',
          'void store.fetch()',
          "const label = 'fetch()'",
        ].join('\n'),
        pageReads,
        {},
      ),
    ).toEqual([])
  })

  it('Guard 1 enforces no direct client reads or fetch( in route screens and Shell', () => {
    const violations = ROUTE_SCREENS.flatMap((screen) =>
      findDirectClientReads(screen, SRC_TSX[screen], pageReads),
    )
    expect(violations).toEqual([])
  })

  it('Guard 2 flags ungated Loading… literals and ignores PageLoading or comments', () => {
    expect(
      findUngatedLoading('./Probe.tsx', 'return <p>Loading…</p>', new Set()),
    ).toEqual(['./Probe.tsx:1: Loading…'])

    expect(
      findUngatedLoading(
        './Probe.tsx',
        '/** "Loading…" in JSDoc */\nreturn <PageLoading drawn={loadingDrawn} />',
        new Set(),
      ),
    ).toEqual([])
  })

  it('Guard 2 finds no ungated Loading… copy in web/src/**/*.tsx', () => {
    const violations = Object.entries(SRC_TSX).flatMap(([path, source]) =>
      findUngatedLoading(path, source),
    )
    expect(violations).toEqual([])
  })

  it('Guard 3 flags raw IS_REACT_ACT_ENVIRONMENT assignments and ignores reads or comments', () => {
    expect(
      findRawActAssignments(
        './Probe.test.tsx',
        'globalThis.IS_REACT_ACT_ENVIRONMENT = false',
        new Set(),
      ),
    ).toEqual(['./Probe.test.tsx:1: IS_REACT_ACT_ENVIRONMENT ='])

    expect(
      findRawActAssignments(
        './Probe.test.tsx',
        [
          '// globalThis.IS_REACT_ACT_ENVIRONMENT = false',
          'const ok = globalThis.IS_REACT_ACT_ENVIRONMENT === true',
          'const current = globalThis.IS_REACT_ACT_ENVIRONMENT',
        ].join('\n'),
        new Set(),
      ),
    ).toEqual([])
  })

  it('Guard 3 finds no raw IS_REACT_ACT_ENVIRONMENT assignments in web/tests/', () => {
    const violations = Object.entries(TEST_SOURCES).flatMap(([path, source]) =>
      findRawActAssignments(path, source),
    )
    expect(violations).toEqual([])
  })

  it('Guard 4 flags 2-arg chunk calls (with or without generics or trailing commas) and passes 3-arg calls', () => {
    expect(
      findMissingChunkGrounds(
        './routeChunks.ts',
        [
          "export const LazyA = chunk(() => import('./A'), PageNotLoaded)",
          "export const LazyB = chunk<Props>(() => import('./B'), PageNotLoaded)",
          'export const LazyC = chunk<ComponentProps<typeof C>>(',
          "  () => import('./C'),",
          '  PageNotLoaded,',
          ')',
          'export const LazyD = chunk(',
          "  () => import('./D'),",
          '  PageNotLoaded,',
          ')',
        ].join('\n'),
      ),
    ).toEqual({
      checked: 4,
      violations: [
        './routeChunks.ts:1: chunk(...) call without 3 explicit arguments',
        './routeChunks.ts:2: chunk(...) call without 3 explicit arguments',
        './routeChunks.ts:3: chunk(...) call without 3 explicit arguments',
        './routeChunks.ts:7: chunk(...) call without 3 explicit arguments',
      ],
    })

    expect(
      findMissingChunkGrounds(
        './routeChunks.ts',
        [
          'function chunk<P extends object>(fetch: P, failed: P, Ground: P) {}',
          "// chunk(() => import('./Commented'), PageNotLoaded)",
          'const text = \'chunk(() => import("./Quoted"), PageNotLoaded)\'',
          'other.chunk(a, b)',
          'export const LazyE = chunk(',
          "  () => import('./E'),",
          '  PageNotLoaded,',
          '  EGround,',
          ')',
          'export const LazyF = chunk<Props>(',
          "  () => import('./F').then((m) => m.F),",
          '  PageNotLoaded,',
          '  FGround',
          ')',
        ].join('\n'),
      ),
    ).toEqual({ checked: 2, violations: [] })
  })

  it('Guard 4 enforces every chunk(...) call in routeChunks.ts specifies an explicit ground', () => {
    expect(routeChunksSource.trim().length).toBeGreaterThan(0)
    const result = findMissingChunkGrounds(
      './routeChunks.ts',
      routeChunksSource,
    )
    expect(result.checked).toBeGreaterThanOrEqual(7)
    expect(result.violations).toEqual([])
  })
})
