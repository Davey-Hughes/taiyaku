import { readdirSync, readFileSync } from 'node:fs'
import { dirname, join, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { type ESTree, parseSync, Visitor } from 'vite'
import { expect, it } from 'vitest'

const WEB = fileURLToPath(new URL('../', import.meta.url))
const VITEST_MODULE_CALLS = new Set([
  'mock',
  'doMock',
  'unmock',
  'doUnmock',
  'importActual',
  'importMock',
])

function scriptsUnder(directory: string): string[] {
  return readdirSync(join(WEB, directory), {
    recursive: true,
    withFileTypes: true,
  })
    .filter((entry) => entry.isFile() && /\.tsx?$/.test(entry.name))
    .map((entry) => join(entry.parentPath, entry.name))
    .sort()
}

it('component imports resolve on case-insensitive filesystems', () => {
  const sources = scriptsUnder('src')
  const tests = scriptsUnder('tests')
  expect(sources.length).toBeGreaterThan(0)
  expect(tests.length).toBeGreaterThan(0)

  const files = [...sources, ...tests]
  const exact = new Set(files)
  const folded = new Set(files.map((file) => file.toLowerCase()))
  const offending: string[] = []
  let importer: string

  const check = (node: ESTree.Node | null | undefined) => {
    const specifier =
      node?.type === 'Literal'
        ? node.value
        : node?.type === 'TemplateLiteral' && node.expressions.length === 0
          ? node.quasis[0].value.cooked
          : undefined
    if (typeof specifier !== 'string' || !/^\.\.?\//.test(specifier)) return

    // Vite resolves the filename before reattaching the query or fragment.
    const [filename] = specifier.split(/[?#]/, 1)
    const target = resolve(dirname(importer), filename)
    // Vite tries .ts first; an exact .ts match is a helper import.
    if (
      exact.has(`${target}.tsx`) &&
      !exact.has(`${target}.ts`) &&
      folded.has(`${target}.ts`.toLowerCase())
    ) {
      offending.push(`${relative(WEB, importer)}: ${specifier}`)
    }
  }

  const visitor = new Visitor({
    ImportDeclaration: (node) => check(node.source),
    ExportNamedDeclaration: (node) => check(node.source),
    ExportAllDeclaration: (node) => check(node.source),
    ImportExpression: (node) => check(node.source),
    TSImportType: (node) => check(node.source),
    CallExpression: ({ callee, arguments: args }) => {
      if (
        callee.type !== 'MemberExpression' ||
        callee.object.type !== 'Identifier' ||
        (callee.object.name !== 'vi' && callee.object.name !== 'vitest')
      ) {
        return
      }
      const { computed, property } = callee
      const method =
        computed && property.type === 'Literal'
          ? property.value
          : !computed && property.type === 'Identifier'
            ? property.name
            : undefined
      if (typeof method === 'string' && VITEST_MODULE_CALLS.has(method)) {
        check(args[0])
      }
    },
  })
  for (importer of files) {
    const parsed = parseSync(importer, readFileSync(importer, 'utf8'))
    if (parsed.errors.length > 0) {
      throw new Error(`${importer} does not parse: ${parsed.errors[0].message}`)
    }
    visitor.visit(parsed.program)
  }
  expect(offending, 'Add .tsx to these component imports').toEqual([])
  // It parses every source and test file, which a busy machine makes slow.
}, 60_000)
