import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { readFile, rmdir, unlink, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { create as readFont } from 'fontkit'
import { build } from 'vite'

const root = fileURLToPath(new URL('../', import.meta.url))
const version = 3
/** @type {{ ssr: Array<{ id: string; entry: string }> }} */
const routesContract = JSON.parse(
  readFileSync(
    new URL('../../docs/contracts/document-routes.json', import.meta.url),
    'utf8',
  ),
)
const routeEntries = Object.fromEntries(
  routesContract.ssr.map((route) => [route.id, route.entry]),
)

const assetHash = (/** @type {string | Buffer} */ bytes) =>
  createHash('sha256').update(bytes).digest('hex').slice(0, 8)

/** @param {Buffer} bytes @param {string} ranges */
function glyphCoverage(bytes, ranges) {
  const declared = ranges.split(',').map((range) => {
    const match = /^U\+([\dA-F?]{1,6})(?:-([\dA-F]{1,6}))?$/i.exec(range)
    if (
      !match ||
      (match[1].includes('?') && (match[2] || !/^[\dA-F]*\?+$/i.test(match[1])))
    )
      throw new Error(`Invalid Unicode range: ${range}`)
    const low = Number.parseInt(match[1].replaceAll('?', '0'), 16)
    const high = Number.parseInt(match[2] ?? match[1].replaceAll('?', 'F'), 16)
    if (low > high || high > 0x10ffff)
      throw new Error(`Invalid Unicode range: ${range}`)
    return [low, high]
  })
  if (bytes.subarray(0, 4).toString() !== 'wOF2')
    throw new Error('Expected WOFF2 for a title face')
  const font = readFont(bytes)
  if (!('characterSet' in font)) throw new Error('Expected a single title face')
  /** @type {[number, number][]} */
  const coverage = []
  for (const cp of [...new Set(font.characterSet)].sort((a, b) => a - b)) {
    if (
      !declared.some(([low, high]) => low <= cp && cp <= high) ||
      !font.hasGlyphForCodePoint(cp)
    )
      continue
    const last = coverage.at(-1)
    if (last && last[1] + 1 === cp) last[1] = cp
    else coverage.push([cp, cp])
  }
  return {
    fontSha256: createHash('sha256').update(bytes).digest('hex'),
    ranges: coverage,
  }
}

/**
 * Override only the first-paint faces. Keeping the original stylesheet
 * linked lets Vite deduplicate it when a lazy route module loads.
 * @param {string} clientDir
 * @param {string} original
 */
async function firstPaintCss(clientDir, original) {
  const css = await readFile(join(clientDir, original), 'utf8')
  const remaining = new Set([
    ...['600', '700'].map(
      (weight) => `shippori-mincho-b1-latin-${weight}-normal`,
    ),
    ...['400', '500', '700'].map(
      (weight) => `zen-kaku-gothic-new-latin-${weight}-normal`,
    ),
    ...['104', '115'].map(
      (subset) => `shippori-mincho-b1-${subset}-700-normal`,
    ),
  ])
  const overrides = []
  const titleFaces = []
  const titleCoverage = []
  for (const [rule] of css.matchAll(/@font-face\{[^{}]*\}/g)) {
    const source = /url\(\/(assets\/([\w-]+-normal)-[\w-]+\.woff2)\)/.exec(rule)
    const title = [
      'font-family:Shippori Mincho B1',
      'font-style:normal',
      'font-weight:600',
    ].every((descriptor) => rule.split(/[;{}]/).includes(descriptor))
    const overlay = source ? remaining.delete(source[2]) : false
    if (!title && !overlay) continue
    const inline = /url\(data:font\/woff2;base64,([A-Za-z0-9+/=]+)\)/.exec(rule)
    const bytes = source
      ? await readFile(join(clientDir, source[1]))
      : inline
        ? Buffer.from(inline[1], 'base64')
        : null
    if (!bytes) throw new Error('Unsupported first-paint font source')
    const ranges = /;unicode-range:([^;}]+)\}/.exec(rule)?.[1]
    if (title) {
      if (!ranges) throw new Error('Missing title font Unicode range')
      titleCoverage.push(glyphCoverage(bytes, ranges))
    }
    if (!source) continue
    const contents = rule.replace(
      source[0],
      `url(data:font/woff2;base64,${bytes.toString('base64')})`,
    )
    if (overlay) {
      overrides.push(contents)
    } else {
      const asset = `assets/title-face-${assetHash(contents)}.css`
      await writeFile(join(clientDir, asset), contents)
      titleFaces.push({
        file: asset,
        bytes: Buffer.byteLength(contents),
        ranges,
      })
    }
  }
  if (remaining.size)
    throw new Error(`Missing first-paint fonts: ${[...remaining].join(', ')}`)
  const contents = overrides.join('\n')
  const overlay = `assets/first-paint-${assetHash(contents)}.css`
  await writeFile(join(clientDir, overlay), contents)
  return { firstCss: { original, overlay }, titleFaces, titleCoverage }
}

/**
 * Follow static imports only; the route's other lazy chunks are not needed
 * for first paint.
 * @param {import('vite').Manifest} manifest
 * @param {string} entry
 * @param {Set<string>} linked
 */
function routeCss(manifest, entry, linked) {
  const visited = new Set()
  const css = new Set()
  /** @param {string} key */
  function visit(key) {
    if (visited.has(key)) return
    visited.add(key)
    const chunk = manifest[key]
    if (!chunk) throw new Error(`Missing client manifest entry: ${key}`)
    for (const dependency of chunk.imports ?? []) visit(dependency)
    for (const file of chunk.css ?? []) {
      if (!linked.has(file)) css.add(file)
    }
  }
  visit(entry)
  return [...css]
}

/**
 * @param {string} clientDir
 * @param {string} rendererDir
 * @param {Pick<import('vite').UserConfig, 'resolve' | 'plugins' | 'logLevel'>} [options]
 */
export async function buildRenderer(clientDir, rendererDir, options) {
  // Invalidate any old pair before a rebuild that could fail partway through.
  const pairPath = join(rendererDir, 'pair.json')
  await unlink(pairPath).catch((error) => {
    if (error.code !== 'ENOENT') throw error
  })
  await build({
    ...options,
    root,
    build: { outDir: clientDir, emptyOutDir: true, manifest: true },
  })
  const manifestDir = join(clientDir, '.vite')
  const manifestPath = join(manifestDir, 'manifest.json')
  const manifest = JSON.parse(await readFile(manifestPath, 'utf8'))
  await unlink(manifestPath)
  await rmdir(manifestDir)

  const template = await readFile(join(clientDir, 'index.html'))
  const buildId = createHash('sha256').update(template).digest('hex')
  const theme = await readFile(join(clientDir, 'theme.js'))
  const historyGuard = {
    version: 1,
    themeSha256: createHash('sha256').update(theme).digest('hex'),
  }
  const linked = new Set(
    Array.from(
      template
        .toString('utf8')
        .matchAll(/<link\b[^>]*\brel="stylesheet"[^>]*\bhref="\/([^"]+)"/g),
      ([, file]) => file,
    ),
  )
  const [original] = linked
  if (linked.size !== 1)
    throw new Error('Expected one stylesheet in the built app template')
  const { firstCss, titleFaces, titleCoverage } = await firstPaintCss(
    clientDir,
    original,
  )
  const css = Object.fromEntries(
    Object.entries(routeEntries).map(([route, entry]) => [
      route,
      routeCss(manifest, entry, linked),
    ]),
  )
  await build({
    ...options,
    root,
    publicDir: false,
    define: {
      'process.env.NODE_ENV': JSON.stringify('production'),
      __RENDER_PROTOCOL_VERSION__: JSON.stringify(version),
      __RENDER_BUILD_ID__: JSON.stringify(buildId),
    },
    ssr: { noExternal: true },
    build: {
      ssr: join(root, 'src/renderWorker.ts'),
      target: 'node26',
      outDir: rendererDir,
      emptyOutDir: true,
      rolldownOptions: {
        output: { entryFileNames: 'worker.mjs', codeSplitting: false },
      },
    },
  })
  await writeFile(
    pairPath,
    JSON.stringify({
      version,
      buildId,
      css,
      historyGuard,
      firstCss,
      titleFaces,
      titleCoverage,
    }),
  )
}

if (
  process.argv[1] &&
  import.meta.url === pathToFileURL(process.argv[1]).href
) {
  process.env.NODE_ENV = 'production'
  await buildRenderer(join(root, 'dist'), join(root, 'dist-renderer'))
}
