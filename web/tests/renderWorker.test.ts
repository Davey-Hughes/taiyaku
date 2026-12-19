import { spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { once } from 'node:events'
import {
  mkdtempDisposable,
  readFile,
  readdir,
  writeFile,
} from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'
import { runInNewContext } from 'node:vm'
// @ts-expect-error jsdom does not ship declarations.
import { JSDOM } from 'jsdom'
import { expect, it, vi } from 'vitest'
import type { DocumentStart } from '../src/documentStart'
import { ABOUT } from './support/about'
import { seriesCard } from './support/continueRow'
import { waitingLibrary, waitingLibraryScan } from './support/libraries'

const start: DocumentStart = {
  version: 1,
  page: 'library',
  url: '/',
  library: null,
  presentation: {
    coverSize: 144,
    continueStrip: true,
    seriesAndBooks: 'together',
    panel: 'button',
    alwaysShowAligned: false,
    showFullGridTitles: false,
    theme: 'system',
    locale: 'en',
  },
  account: {
    user_id: 1,
    admin: false,
    can_download: false,
    can_stream: true,
    can_stamp: false,
  },
  status: { libraries: [], restricted: false },
  about: ABOUT,
  grid: {
    series: [
      { ...seriesCard(1), title: 'Zebra' },
      { ...seriesCard(2), title: 'Älg' },
    ],
    unfiled: [],
  },
  home: { continuing: [], added: [], read: [] },
}

async function expectStartupRecovery(html: string, earlyScript: string) {
  const { window }: { window: Window & typeof globalThis } = new JSDOM(html, {
    url: 'https://taiyaku.example/',
    runScripts: 'outside-only',
  })
  try {
    const { document } = window
    const modules = document.querySelectorAll('script[type="module"][src]')
    expect(modules).toHaveLength(1)
    const early = document.querySelector('script[src="/theme.js"]')
    expect(early?.compareDocumentPosition(modules[0])).toBe(
      window.Node.DOCUMENT_POSITION_FOLLOWING,
    )
    const ready = once(document, 'DOMContentLoaded')
    window.eval(earlyScript)
    modules[0].dispatchEvent(new window.Event('error'))
    await ready
    const root = document.getElementById('root')
    expect(root?.hidden).toBe(true)
    const buttons = document.querySelectorAll('button')
    expect(buttons).toHaveLength(1)
    expect(buttons[0].textContent).toBe('Reload')
    expect(buttons[0].closest('#root')).toBeNull()
  } finally {
    window.close()
  }
}

it('worker_pairs_and_renders_one_frame_at_a_time', async () => {
  await using dir = await mkdtempDisposable(join(tmpdir(), 'taiyaku-renderer-'))
  const client = join(dir.path, 'dist')
  const renderer = join(dir.path, 'dist-renderer')
  // The web CI job does not build the reader's WASM; this export is never
  // called by Library. Build the real app with just that dependency replaced.
  const wasm = join(dir.path, 'wasm.mjs')
  await writeFile(wasm, 'export default () => {}; export class WasmSidecar {}')
  const routeStyles = {
    Account: join(dir.path, 'account-fixture.css'),
    Config: join(dir.path, 'config-fixture.css'),
  }
  for (const [route, file] of Object.entries(routeStyles)) {
    await writeFile(file, `body { --paired-route: ${route.toLowerCase()}; }`)
  }
  const { buildRenderer } = await import('../scripts/build-renderer.mjs')
  vi.stubEnv('NODE_ENV', 'production')
  try {
    await buildRenderer(client, renderer, {
      resolve: { alias: { 'taiyaku-wasm': wasm } },
      plugins: [
        {
          name: 'test-route-stylesheets',
          transform(source, id, options) {
            if (options?.ssr) return
            for (const [route, file] of Object.entries(routeStyles)) {
              if (id.endsWith(`/src/${route}.tsx`)) {
                return `import ${JSON.stringify(file)};\n${source}`
              }
            }
          },
        },
      ],
    })
  } finally {
    vi.unstubAllEnvs()
  }

  const template = await readFile(join(client, 'index.html'))
  const buildId = createHash('sha256').update(template).digest('hex')
  const theme = await readFile(join(client, 'theme.js'))
  await expectStartupRecovery(template.toString('utf8'), theme.toString('utf8'))
  const themeSha256 = createHash('sha256').update(theme).digest('hex')
  const pair = JSON.parse(await readFile(join(renderer, 'pair.json'), 'utf8'))
  expect(pair).toMatchObject({
    version: 2,
    buildId,
    historyGuard: { version: 1, themeSha256 },
    css: { library: [] },
  })
  const original = /<link[^>]*rel="stylesheet"[^>]*href="\/([^"]+)"/.exec(
    template.toString(),
  )?.[1]
  expect(pair.firstCss).toMatchObject({ original })
  expect(pair.firstCss.overlay).toMatch(
    /^assets\/first-paint-[a-f0-9]{8}\.css$/,
  )
  expect(template.toString()).not.toContain(pair.firstCss.overlay)
  const first = await readFile(join(client, pair.firstCss.overlay), 'utf8')
  const staticCss = await readFile(join(client, pair.firstCss.original), 'utf8')
  expect(staticCss).toContain('data:font/woff2;base64,')
  const selectedFaces = [
    ...staticCss.matchAll(
      /@font-face\{[^{}]*url\(\/(assets\/(?:shippori-mincho-b1-(?:latin-(?:600|700)|(?:104|115)-700)|zen-kaku-gothic-new-latin-(?:400|500|700))-normal-[\w-]+\.woff2)\)[^{}]*\}/g,
    ),
  ]
  expect(selectedFaces).toHaveLength(7)
  const overrides = await Promise.all(
    selectedFaces.map(async ([rule, file]) => {
      const bytes = await readFile(join(client, file!))
      return rule.replace(
        `url(/${file})`,
        `url(data:font/woff2;base64,${bytes.toString('base64')})`,
      )
    }),
  )
  expect(first).toEqual(overrides.join('\n'))
  const titleRules = [
    ...staticCss.matchAll(
      /(@font-face\{font-family:Shippori Mincho B1;font-style:normal;[^{}]*font-weight:600;src:url\(\/(assets\/shippori-mincho-b1-(?!latin-)[\w-]+-600-normal-[\w-]+\.woff2)\)[^{}]*unicode-range:([^}]+)\})/g,
    ),
  ]
  expect(titleRules.length).toBeGreaterThan(0)
  const titleFaces = await Promise.all(
    titleRules.map(async ([, rule, font, ranges]) => {
      const fontBytes = await readFile(join(client, font!))
      expect(fontBytes.subarray(0, 4).toString()).toBe('wOF2')
      const contents = rule!.replace(
        `url(/${font})`,
        `url(data:font/woff2;base64,${fontBytes.toString('base64')})`,
      )
      const hash = createHash('sha256')
        .update(contents)
        .digest('hex')
        .slice(0, 8)
      const file = `assets/title-face-${hash}.css`
      expect(await readFile(join(client, file), 'utf8')).toBe(contents)
      expect(template.toString()).not.toContain(file)
      return { file, bytes: Buffer.byteLength(contents), ranges }
    }),
  )
  expect(pair.titleFaces).toEqual(titleFaces)
  const referenceMarkCoverage = pair.titleCoverage?.filter(
    ({ ranges }: { ranges: [number, number][] }) =>
      ranges.some(([start, end]) => start <= 0x203b && 0x203b <= end),
  )
  expect(referenceMarkCoverage).toHaveLength(1)
  const [referenceMarkRule] = titleRules.filter(([, , font]) =>
    /-113-600-normal-/.test(font!),
  )
  expect(referenceMarkCoverage[0].fontSha256).toBe(
    createHash('sha256')
      .update(await readFile(join(client, referenceMarkRule![2]!)))
      .digest('hex'),
  )
  expect(
    (await readdir(join(client, 'assets')))
      .filter((file) => file.startsWith('title-face-'))
      .sort(),
  ).toEqual(titleFaces.map(({ file }) => file.slice('assets/'.length)).sort())
  const page = Object.assign(new EventTarget(), {
    location: { reload: vi.fn() },
  })
  let root: { hidden: boolean } | null = null
  runInNewContext(theme.toString('utf8'), {
    window: page,
    document: {
      querySelector(selector: string) {
        expect(selector).toBe('#root[data-protected-document]')
        return root
      },
    },
  })
  root = { hidden: false }
  page.dispatchEvent(Object.assign(new Event('pagehide'), { persisted: true }))
  expect(root.hidden).toBe(true)
  page.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: true }))
  expect(page.location.reload).toHaveBeenCalledTimes(1)
  expect(pair.css.account).toHaveLength(1)
  const [stylesheet] = pair.css.account
  expect(stylesheet).toMatch(/^assets\/[^/]+-[\w-]{8}\.css$/)
  expect(await readFile(join(client, stylesheet), 'utf8')).toContain(
    '--paired-route:account',
  )
  expect(pair.css['config-libraries']).toHaveLength(1)
  expect(
    await readFile(join(client, pair.css['config-libraries'][0]), 'utf8'),
  ).toContain('--paired-route:config')
  expect(await readdir(client)).not.toContain('.vite')
  expect((await readdir(renderer)).sort()).toEqual(['pair.json', 'worker.mjs'])
  expect(
    (await readdir(client, { recursive: true })).filter((file) =>
      /(?:worker\.mjs|pair\.json)$/.test(file),
    ),
  ).toEqual([])

  const child = spawn(process.execPath, [join(renderer, 'worker.mjs')], {
    cwd: dir.path,
    env: {},
  })
  const exited = once(child, 'exit')
  let diagnostic = ''
  child.stderr.setEncoding('utf8').on('data', (text) => {
    diagnostic += text
  })
  const stdout = createInterface({ input: child.stdout })
  const frames = stdout[Symbol.asyncIterator]()
  const next = async () => {
    const frame = await frames.next()
    if (frame.done) {
      await exited
      throw new Error(`worker stdout closed before a reply: ${diagnostic}`)
    }
    return JSON.parse(frame.value)
  }
  const write = (line: string) => child.stdin.write(`${line}\n`)

  try {
    expect(await next()).toEqual({ version: 2, buildId })
    write(JSON.stringify({ id: '1', seed: start }))
    expect(await next()).toEqual({
      id: '1',
      html: expect.stringContaining('<main id="content"'),
      titleOrder: ['series:2', 'series:1'],
    })
    write(JSON.stringify({ id: '2', seed: null }))
    expect(await next()).toEqual({ id: '2', error: 'invalid_seed' })
    write(JSON.stringify({ id: '3', seed: { ...start, page: 'unsupported' } }))
    expect(await next()).toEqual({ id: '3', error: 'invalid_seed' })
    write(
      JSON.stringify({
        id: '4',
        seed: { ...start, url: '/?library=7&sort=added', library: 7 },
      }),
    )
    expect(await next()).toEqual({
      id: '4',
      html: expect.stringContaining('<main id="content"'),
    })
    const account = {
      version: 1,
      page: 'account',
      url: '/account',
      account: start.account,
      status: start.status,
      about: start.about,
      presentation: start.presentation,
      catalogOrigin: 'https://public.example',
      keys: [
        { id: 7, name: 'A tablet', created: '2026-12-07', last_used: null },
      ],
      sessions: [],
    }
    write(JSON.stringify({ id: '5', seed: account }))
    const rendered = await next()
    expect(rendered).toEqual({
      id: '5',
      html: expect.stringContaining('A tablet'),
    })
    expect(rendered.html).toContain('https://public.example/opds/v1.2/catalog')
    write(
      JSON.stringify({ id: '6', seed: { ...account, catalogOrigin: null } }),
    )
    expect(await next()).toEqual({ id: '6', error: 'invalid_seed' })
    const config = {
      version: 1,
      url: '/config/libraries',
      page: 'configLibraries',
      account: { ...start.account, admin: true },
      status: start.status,
      about: start.about,
      presentation: start.presentation,
      libraries: [waitingLibrary],
      scans: waitingLibraryScan,
    }
    write(JSON.stringify({ id: '7', seed: config }))
    const libraries = await next()
    expect(libraries).toEqual({
      id: '7',
      html: expect.stringContaining('<table class="config-table"'),
    })
    expect(libraries.html).toContain('Waiting for another job')
    for (const seed of [
      { ...config, url: '/config/libraries/Kids' },
      { ...config, scans: null },
      { ...config, libraries: null },
    ]) {
      write(JSON.stringify({ id: '8', seed }))
      expect(await next()).toEqual({ id: '8', error: 'invalid_seed' })
    }
    const seriesSeed = {
      version: 1,
      url: '/series/12?library=7',
      page: 'series',
      id: 12,
      library: 7,
      account: { ...start.account, admin: true },
      status: start.status,
      about: start.about,
      presentation: start.presentation,
      series: {
        ...seriesCard(12),
        title: 'Worker Series',
        custom_cover: false,
        titles: [],
      },
      works: [],
      scans: waitingLibraryScan,
    }
    write(JSON.stringify({ id: '9', seed: seriesSeed }))
    const seriesReply = await next()
    expect(seriesReply).toEqual({
      id: '9',
      html: expect.stringContaining('Worker Series'),
    })
    const workSeed = {
      version: 1,
      url: '/works/worker-v01',
      page: 'workCuration',
      slug: 'worker-v01',
      account: { ...start.account, admin: true },
      status: start.status,
      about: start.about,
      presentation: start.presentation,
      curation: {
        slug: 'worker-v01',
        title: 'Worker Vol 1',
        volume: 1,
        volume_end: null,
        chapter_entry: false,
        series: { id: 12, title: 'Worker Series' },
        editions: [],
        kept_apart: [],
        target_volumes: [],
      },
      scans: waitingLibraryScan,
    }
    write(JSON.stringify({ id: '10', seed: workSeed }))
    const workReply = await next()
    expect(workReply).toEqual({
      id: '10',
      html: expect.stringContaining('class="work-curation"'),
    })
    expect(workReply.html).toContain('Volume 1')
    write(
      JSON.stringify({
        id: '11',
        seed: { ...workSeed, url: '/works/mismatch-v01' },
      }),
    )
    expect(await next()).toEqual({ id: '11', error: 'invalid_seed' })
    const longestId = '18446744073709551615'
    const seed = JSON.stringify(start)
    const padding = ' '.repeat(4 * 1024 * 1024 - Buffer.byteLength(seed))
    write(`{"id":"${longestId}","seed":${seed}${padding}}`)
    expect(await next()).toEqual({
      id: longestId,
      html: expect.stringContaining('<main id="content"'),
      titleOrder: ['series:2', 'series:1'],
    })
    child.stdin.end('{\n')
    expect(await exited).toEqual([1, null])
    expect((await frames.next()).done).toBe(true)
  } finally {
    child.kill()
    stdout.close()
    await exited
  }
}, 60_000)
