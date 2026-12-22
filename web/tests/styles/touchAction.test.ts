/**
 * **Where `touch-action` is set in `web/src`, read from the files on disk**
 * (O681). `base.css`'s rule on every element takes the double-tap zoom away
 * (O673), and `*` has no specificity, so any other rule or inline style that
 * sets `touch-action` wins over it on its element. CI runs no browser, so
 * this is what it holds of that: every stylesheet and script under `src/`,
 * nested directories included, sets `touch-action` exactly where `ALLOWED`
 * says, once each, and nowhere else.
 *
 * **In a stylesheet** every declaration counts, with the selector and the
 * at-rules around it, nested rules included, and so does the `all` shorthand,
 * which resets `touch-action` with every other property; a comment does not.
 * **In a script** the parse Vite already ships counts a style object's key, an
 * assignment to a style's property, and a string that is the property's name
 * (as `setProperty` takes it) or holds a declaration of it (as `cssText` or a
 * `style` attribute does); such a string counts wherever it stands, since a
 * string cannot say whether it is read or written. Comments and JSX text are
 * prose and do not count; nor does reading `.touchAction`, an unquoted
 * destructured or typed name, a regular expression, a name built at runtime,
 * or `all`, which a script names for too much else to count as a style. CSS
 * that a plugin generates or a dependency ships, such as the `@fontsource`
 * stylesheets `tokens.css` imports, and the HTML outside `src/`, are not read
 * either.
 */

import {
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join, relative, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseSync } from 'vite'
import { describe, expect, it } from 'vitest'

const SRC = fileURLToPath(new URL('../../src', import.meta.url))

/** Each setting `src/` is meant to hold, and so may hold once. */
const ALLOWED = [
  'styles/admin.css .account .arrangement-handle { touch-action: none }',
  'styles/base.css *, ::before, ::after, ::backdrop { touch-action: manipulation }',
  'styles/book.css .book-scrubber { touch-action: none }',
]

type Setting = { file: string; line: number; where: string; text: string }

const PROPERTY = /^(?:webkit|moz|ms)?touchaction$/
const DECLARATION = /(?<![\w-])(?:-[a-z]+-)?touch-action\s*:/i

/** Whether `name`, in either spelling, is the property. */
function isProperty(name: unknown): boolean {
  return (
    typeof name === 'string' &&
    PROPERTY.test(name.replace(/-/g, '').toLowerCase())
  )
}

function lineAt(text: string, offset: number): number {
  return text.slice(0, offset).split('\n').length
}

const collapse = (text: string) => text.replace(/\s+/g, ' ').trim()

const CSS_TOKEN =
  /\/\*[\s\S]*?(?:\*\/|$)|\\[\s\S]|"(?:[^"\\\n]|\\[\s\S])*"?|'(?:[^'\\\n]|\\[\s\S])*'?/g

/**
 * Every `touch-action` declaration in `css`, with the block heads around it.
 * Comments are blanked in place, so offsets and lines hold, and a brace or
 * semicolon inside a string or a `url(…)` splits nothing.
 */
function cssSettings(file: string, source: string): Setting[] {
  const css = source.replace(CSS_TOKEN, (token) =>
    token.startsWith('/*') ? token.replace(/[^\n]/g, ' ') : token,
  )
  const found: Setting[] = []
  const heads: string[] = []
  let start = 0
  let parens = 0
  const end = (at: number) => {
    const text = css.slice(start, at)
    const declared = /^\s*((?:-[a-z]+-)?touch-action|all)\s*:([\s\S]*)$/i.exec(
      text,
    )
    if (declared) {
      found.push({
        file,
        line: lineAt(css, start + text.search(/\S/)),
        where: heads.join(' { '),
        text: `${declared[1]}: ${collapse(declared[2])}`,
      })
    }
    start = at + 1
  }
  for (let i = 0; i < css.length; i++) {
    const char = css[i]
    if (char === '\\') i++
    else if (char === '"' || char === "'") {
      CSS_TOKEN.lastIndex = i
      const string = CSS_TOKEN.exec(css)
      i += (string?.index === i ? string[0].length : 1) - 1
    } else if (char === '(') parens++
    else if (char === ')') parens = Math.max(0, parens - 1)
    else if (parens > 0) continue
    else if (char === '{') {
      heads.push(collapse(css.slice(start, i)))
      start = i + 1
    } else if (char === ';') end(i)
    else if (char === '}') {
      end(i)
      heads.pop()
    }
  }
  end(css.length)
  return found
}

type AstNode = {
  type: string
  start: number
  end: number
  [key: string]: unknown
}

const isNode = (value: unknown): value is AstNode =>
  typeof value === 'object' &&
  value !== null &&
  typeof (value as AstNode).type === 'string'

/** A key's or a member's name, when it is written out rather than computed. */
function nameOf(key: unknown, computed: unknown): unknown {
  if (!isNode(key)) return undefined
  if (key.type === 'Identifier' && !computed) return key.name
  if (key.type === 'Literal') return key.value
  return undefined
}

/**
 * Whether an assignment's target writes the property: a member named for it,
 * however a type assertion wraps it or a destructuring pattern holds it.
 */
function assigns(target: unknown): boolean {
  if (!isNode(target)) return false
  if (
    target.type === 'MemberExpression' &&
    isProperty(nameOf(target.property, target.computed))
  ) {
    return true
  }
  if (target.type === 'MemberExpression') return false
  return Object.values(target).some((child) =>
    (Array.isArray(child) ? child : [child]).some(assigns),
  )
}

/** What kind of setting `node` is, if it sets `touch-action` at all. */
function settingAt(node: AstNode, parent: AstNode | undefined) {
  if (
    node.type === 'Property' &&
    parent?.type === 'ObjectExpression' &&
    isProperty(nameOf(node.key, node.computed))
  ) {
    return 'key'
  }
  if (node.type === 'AssignmentExpression' && assigns(node.left)) {
    return 'assignment'
  }
  const text =
    node.type === 'Literal'
      ? node.value
      : node.type === 'TemplateElement'
        ? ((node.value as { cooked?: string; raw: string }).cooked ??
          (node.value as { raw: string }).raw)
        : undefined
  if (typeof text !== 'string') return undefined
  if (isProperty(text)) return 'name'
  if (DECLARATION.test(text)) return 'declaration'
  return undefined
}

/** Every place a script under `src/` sets `touch-action`. */
function scriptSettings(file: string, source: string): Setting[] {
  const parsed = parseSync(file, source, {
    lang: /x$/.test(file) ? 'tsx' : 'ts',
  })
  if (parsed.errors.length > 0) {
    throw new Error(`${file} does not parse: ${parsed.errors[0].message}`)
  }
  const found: Setting[] = []
  const visit = (node: AstNode, parent: AstNode | undefined): void => {
    const where = settingAt(node, parent)
    if (where !== undefined) {
      found.push({
        file,
        line: lineAt(source, node.start),
        where,
        text: collapse(source.slice(node.start, node.end)).slice(0, 80),
      })
      return
    }
    for (const child of Object.values(node)) {
      for (const each of Array.isArray(child) ? child : [child]) {
        if (isNode(each)) visit(each, node)
      }
    }
  }
  visit(parsed.program as unknown as AstNode, undefined)
  return found
}

/**
 * Every stylesheet and script under `root`, by its path from there. An entry
 * describes a link rather than what it points to, so a link is read when it
 * points to a regular file, as a build would read it, and an editor's lock
 * link that points nowhere, such as Emacs's `.#name.tsx`, is skipped rather
 * than failing the walk.
 */
function sourcesUnder(root: string): string[] {
  return readdirSync(root, { recursive: true, withFileTypes: true })
    .filter(
      (entry) =>
        entry.isFile() ||
        (entry.isSymbolicLink() &&
          statSync(join(entry.parentPath, entry.name), {
            throwIfNoEntry: false,
          })?.isFile() === true),
    )
    .filter((entry) => /\.(?:css|[cm]?[jt]sx?)$/.test(entry.name))
    .map((entry) => relative(root, join(entry.parentPath, entry.name)))
    .map((name) => name.split(sep).join('/'))
    .sort()
}

const FILES = sourcesUnder(SRC)

function settingsOf(file: string): Setting[] {
  const source = readFileSync(join(SRC, file), 'utf8')
  return file.endsWith('.css')
    ? cssSettings(file, source)
    : scriptSettings(file, source)
}

const shown = ({ where, text }: Setting) => `${where} { ${text} }`

describe('touch-action across web/src', () => {
  it('reads every stylesheet and script under src, nested directories included', () => {
    expect(FILES).toEqual(
      expect.arrayContaining([
        'BookReader.tsx',
        'modules/zoom.ts',
        'styles/base.css',
        'styles/book.css',
        'styles/reader.css',
      ]),
    )
  })

  it('skips a link to nowhere and a directory named like a stylesheet, linked or not', () => {
    const root = mkdtempSync(join(tmpdir(), 'touch-action-'))
    try {
      mkdirSync(join(root, 'nested'))
      mkdirSync(join(root, 'dir.css'))
      writeFileSync(join(root, 'a.css'), '')
      writeFileSync(join(root, 'nested', 'b.tsx'), '')
      writeFileSync(join(root, 'notes.txt'), '')
      symlinkSync(join(root, 'nowhere'), join(root, '.#c.tsx'))
      symlinkSync(join(root, 'dir.css'), join(root, 'dirlink.css'))
      expect(sourcesUnder(root)).toEqual(['a.css', 'nested/b.tsx'])
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })

  it('reads a link to a stylesheet or script as the file it points to', () => {
    const root = mkdtempSync(join(tmpdir(), 'touch-action-'))
    try {
      mkdirSync(join(root, 'nested'))
      writeFileSync(join(root, 'a.css'), '')
      symlinkSync(join(root, 'a.css'), join(root, 'nested', 'b.css'))
      expect(sourcesUnder(root)).toEqual(['a.css', 'nested/b.css'])
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })

  it('sets touch-action only where ALLOWED says, once each', () => {
    const missing = [...ALLOWED]
    const unexpected: string[] = []
    for (const setting of FILES.flatMap(settingsOf)) {
      const at = missing.indexOf(`${setting.file} ${shown(setting)}`)
      if (at >= 0) missing.splice(at, 1)
      else unexpected.push(`${setting.file}:${setting.line} ${shown(setting)}`)
    }
    expect({ unexpected, missing }).toEqual({ unexpected: [], missing: [] })
  })

  it('reads the comment in reader.css as prose', () => {
    const source = readFileSync(join(SRC, 'styles/reader.css'), 'utf8')
    expect(source).toMatch(/touch-action: manipulation/)
    expect(cssSettings('styles/reader.css', source)).toEqual([])
  })

  it('finds a declaration wherever a stylesheet nests it', () => {
    const css = `
      /* .a { touch-action: auto } */
      .a { color: red; TOUCH-ACTION: pan-x !important }
      @media (pointer: coarse) { .b, .c { .d { touch-action: auto } } }
      .e { background: url(data:image/png;base64,AA==); touch-action: none; }
      .f { content: "x; touch-action: auto {"; --touch-action: auto }
      .g { touch-action:
        pan-y }
      .h\\" { color: red } .i { touch-action: none }
      .j { all: unset } .k { -webkit-touch-action: auto }
      .l { background: url(data:x;touch-action:auto) }
      .m\\" { /* x */ touch-action: auto }
      .n { touch-action: auto`
    expect(
      cssSettings('x.css', css).map((s) => `${s.line} ${shown(s)}`),
    ).toEqual([
      '3 .a { TOUCH-ACTION: pan-x !important }',
      '4 @media (pointer: coarse) { .b, .c { .d { touch-action: auto }',
      '5 .e { touch-action: none }',
      '7 .g { touch-action: pan-y }',
      '9 .i { touch-action: none }',
      '10 .j { all: unset }',
      '10 .k { -webkit-touch-action: auto }',
      '12 .m\\" { touch-action: auto }',
      '13 .n { touch-action: auto }',
    ])
  })

  it('finds a script’s inline settings and leaves its prose alone', () => {
    const script = `
      const style = { touchAction: 'auto' }
      const quoted = { 'touch-action': 'auto', ['touchAction']: 'none' }
      el.style.touchAction = 'pan-x'
      el.style['touch-action'] = 'auto'
      el.style.setProperty('touch-action', 'auto')
      el.style.cssText = \`color: red; touch-action: \${value}\`
      const view = <div style={{ touchAction: 'auto' }} />
      // touchAction: 'auto'
      /* el.style.setProperty('touch-action', 'auto') */
      const words = <p>touch-action: auto is the browser's default</p>
      const said = 'a double tap zooms unless touch-action says otherwise'
      const read = getComputedStyle(el).touchAction
      const pattern = /touch-action:/
      el.style.touchAction! = 'none'
      ;[el.style.touchAction] = ['none']
      el.style.cssText = \`color: red;\\ntouch-action: none\`
      el.style.cssText = 'color:red}touch-action:none'
      const prefixed = { WebkitTouchAction: 'auto' }
      const { touchAction } = getComputedStyle(el)
      const custom = '--touch-action: x'
      el.style.cssText = 'TOUCH-ACTION: auto'
    `
    expect(
      scriptSettings('x.tsx', script).map((s) => `${s.line} ${s.where}`),
    ).toEqual([
      '2 key',
      '3 key',
      '3 key',
      '4 assignment',
      '5 assignment',
      '6 name',
      '7 declaration',
      '8 key',
      '15 assignment',
      '16 assignment',
      '17 declaration',
      '18 declaration',
      '19 key',
      '22 declaration',
    ])
  })

  it('throws, naming the file, on a script that does not parse', () => {
    expect(() => scriptSettings('x.ts', 'const = 1')).toThrow(
      /^x\.ts does not parse: /,
    )
  })
})
