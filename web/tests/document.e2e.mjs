// Full-server probe for a disposable fixture. Scan /media/shelf with Synthetic
// Lantern.cbz and Synthetic Comet.cbz into Synthetic Shelf. Scan /media/empty
// into TAIYAKU_TEST_LIBRARY ("Synthetic Empty " plus a fresh 32-digit hex nonce).
// Grant the restricted account only that empty library.
// With TAIYAKU_TEST_MULTILINGUAL=1, also scan Synthetic 夜.cbz (three pages).
// With TAIYAKU_TEST_MULTILINGUAL=reference-mark, use Synthetic ※.cbz instead.
// Optionally set TAIYAKU_TEST_SERIES_ID to a positive integer id present in the
// fixture's grid to also probe /series/:id.
import assert from 'node:assert/strict'
import { mkdir, writeFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { chromium } from 'playwright'

function required(name) {
  const value = process.env[`TAIYAKU_TEST_${name}`]
  assert(value, `Set TAIYAKU_TEST_${name} for the disposable fixture`)
  return value
}

const target = new URL(required('URL'))
assert(
  ['http:', 'https:'].includes(target.protocol) &&
    ['127.0.0.1', '[::1]'].includes(target.hostname) &&
    target.port &&
    target.href === `${target.origin}/`,
  'Use an explicit loopback origin and port for the disposable fixture',
)
const url = (path) => target.origin + path
const admin = { name: required('USER'), password: required('PASSWORD') }
const reader = {
  name: required('RESTRICTED_USER'),
  password: required('RESTRICTED_PASSWORD'),
}
const emptyName = required('LIBRARY')
assert(
  /^Synthetic Empty [0-9a-f]{32}$/.test(emptyName),
  'Use a fresh fixture marker in TAIYAKU_TEST_LIBRARY',
)
assert.notEqual(admin.name, reader.name)
const artifacts = resolve(required('ARTIFACTS'))
const args = process.argv.slice(2)
assert(
  args.length === 0 || (args.length === 1 && args[0] === '--expect-static'),
)
const expectStatic = args.length === 1

const shelf = 'Synthetic Shelf'
const volume = 'Synthetic Lantern'
const otherVolume = 'Synthetic Comet'
const referenceMark = process.env.TAIYAKU_TEST_MULTILINGUAL === 'reference-mark'
const multilingual =
  referenceMark || process.env.TAIYAKU_TEST_MULTILINGUAL === '1'
const multilingualTitle = referenceMark ? 'Synthetic ※' : 'Synthetic 夜'
const multilingualSlug = referenceMark ? 'synthetic' : 'synthetic-夜'
const titleFace = /^\/assets\/title-face-[a-f0-9]{8}\.css$/
const selectedFont = referenceMark
  ? /^\/assets\/shippori-mincho-b1-113-600-normal-[\w-]+\.woff2$/
  : /^\/assets\/shippori-mincho-b1-108-600-normal-[\w-]+\.woff2$/
const rawSeriesId = process.env.TAIYAKU_TEST_SERIES_ID
const requestedSeriesId =
  rawSeriesId === undefined ? undefined : Number(rawSeriesId)
assert(
  requestedSeriesId === undefined ||
    (/^[1-9]\d*$/.test(rawSeriesId) && Number.isSafeInteger(requestedSeriesId)),
  'Use a positive safe integer in TAIYAKU_TEST_SERIES_ID',
)
const config = '/config/libraries'
const statusPath = '/api/library/status'
const listPath = '/api/library/libraries'
const gridPath = '/api/library/series'
const proposalsPath = '/api/library/proposals'
const rulesPath = '/api/library/rules'
const rootsPath = '/api/library/roots'
const usersPath = '/api/library/users'
const backupsPath = '/api/library/backups'
const splitEditionsPath = '/api/library/split-editions'
const csp =
  "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; font-src 'self' data:; img-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
const options = {
  viewport: { width: 1280, height: 800 },
  locale: 'en-US',
  serviceWorkers: 'block',
}

async function contextFor(browser, extraOptions = {}) {
  const context = await browser.newContext({ ...options, ...extraOptions })
  context.setDefaultTimeout(10000)
  // Identical direct loopback connection (no injected latency) in all modes.
  await context.route('**/*', (route) =>
    new URL(route.request().url()).origin === target.origin
      ? route.continue()
      : route.abort(),
  )
  return context
}

async function login(page, user) {
  await page.goto(url('/'))
  await page.getByLabel('Name', { exact: true }).fill(user.name)
  await page.getByLabel('Password', { exact: true }).fill(user.password)
  const signedIn = page.waitForResponse(
    (response) =>
      response.url() === url('/api/session') &&
      response.request().method() === 'POST',
  )
  await page.getByRole('button', { name: 'Sign in' }).click()
  assert.equal((await signedIn).status(), 204)
}

async function readJson(context, path) {
  const response = await context.request.get(url(path), {
    maxRedirects: 0,
  })
  assert.equal(response.status(), 200, `Fixture preflight: ${path}`)
  return response.json()
}

async function checkGrid(context, path, works, expectedSeriesId = undefined) {
  const { series, unfiled } = await readJson(context, path)
  const seriesMatches =
    expectedSeriesId === undefined
      ? series.length === 0
      : series.some((entry) => entry.id === expectedSeriesId)
  assert(
    seriesMatches &&
      unfiled.length === works.length &&
      works.every(([slug, title]) =>
        unfiled.some(
          (work) =>
            work.slug === slug &&
            work.title === title &&
            work.pages === 3 &&
            work.editions.length === 1 &&
            work.editions[0].key === 'raw',
        ),
      ),
    `Fixture preflight: unexpected catalog at ${path}`,
  )
}

async function verifyFixture(adminContext, restrictedContext, readerPage) {
  const status = await readJson(adminContext, statusPath)
  const full = status.libraries.find(({ name }) => name === shelf)
  const empty = status.libraries.find(({ name }) => name === emptyName)
  assert(
    !status.restricted && status.libraries.length === 2 && full && empty,
    'Fixture preflight: expected both libraries and the exact disposable marker',
  )

  const { users } = await readJson(adminContext, '/api/library/users')
  const adminAccount = users.find(({ name }) => name === admin.name)
  const readerAccount = users.find(({ name }) => name === reader.name)
  assert(
    users.length === 2 &&
      adminAccount?.role === 'admin' &&
      readerAccount?.role === 'user' &&
      users.every(({ keys }) => keys.length === 0),
    'Fixture preflight: expected only the two synthetic accounts without keys',
  )
  const adminMe = await readJson(adminContext, '/api/me')
  assert(
    adminMe.admin && adminMe.user_id === adminAccount.id,
    'Fixture preflight: admin identity',
  )

  const works = [
    ['synthetic-comet', otherVolume],
    ['synthetic-lantern', volume],
  ]
  if (multilingual) works.push([multilingualSlug, multilingualTitle])
  await checkGrid(adminContext, gridPath, works, requestedSeriesId)
  await checkGrid(
    adminContext,
    `${gridPath}?library=${full.id}`,
    works,
    requestedSeriesId,
  )
  await checkGrid(adminContext, `${gridPath}?library=${empty.id}`, [])
  let seriesInfo
  if (requestedSeriesId !== undefined) {
    const detail = await readJson(
      adminContext,
      `${gridPath}/${requestedSeriesId}`,
    )
    const marker = referenceMark ? '※' : '夜'
    const hasMultilingual =
      multilingual &&
      [detail.series.title, ...detail.works.map((work) => work.title)].some(
        (title) => title.includes(marker),
      )
    seriesInfo = {
      id: requestedSeriesId,
      title: detail.series.title,
      expectTitleFace: hasMultilingual,
    }
  }
  const { libraries } = await readJson(adminContext, listPath)
  assert(
    libraries.length === 2 &&
      [
        [full.id, '/media/shelf'],
        [empty.id, '/media/empty'],
      ].every(([id, path]) =>
        libraries.some(
          (library) =>
            library.id === id &&
            library.dirs.length === 1 &&
            library.dirs[0].path === path,
        ),
      ),
    'Fixture preflight: expected only the two disposable media directories',
  )

  await login(readerPage, reader)
  const readerMe = await readJson(restrictedContext, '/api/me')
  assert(
    !readerMe.admin && readerMe.user_id === readerAccount.id,
    'Fixture preflight: restricted identity',
  )
  const scope = await readJson(restrictedContext, statusPath)
  assert(
    scope.restricted &&
      scope.libraries.length === 1 &&
      scope.libraries[0].id === empty.id,
    'Fixture preflight: reader must be limited to the marked empty library',
  )
  await checkGrid(restrictedContext, gridPath, [])
  assert.equal(
    (
      await restrictedContext.request.get(url(listPath), { maxRedirects: 0 })
    ).status(),
    403,
  )
  return { fullId: full.id, emptyId: empty.id, seriesInfo }
}

async function expectText(locator, value) {
  await locator
    .getByText(value, { exact: true })
    .first()
    .waitFor({ timeout: 3000 })
}

async function documentResponse(page, path, waitUntil = 'load') {
  const response = await page.goto(url(path), { waitUntil })
  assert.equal(response.url(), url(path))
  assert.equal(response.status(), 200)
  assert.equal(response.headers()['content-security-policy'], csp)
  return response
}

async function staticDocument(response, template) {
  assert.equal(response.headers()['cache-control'], 'no-cache')
  assert(
    (await response.body()).equals(template),
    'Expected the exact static entry document',
  )
}

async function readableAsset(context, path) {
  const response = await context.request.get(url(path), { maxRedirects: 0 })
  assert.equal(response.status(), 200)
  assert.equal(
    response.headers()['cache-control'],
    'public, max-age=31536000, immutable',
  )
  assert.equal(response.headers()['content-security-policy'], csp)
}

async function stylesheets(page) {
  return page
    .locator('link[rel="stylesheet"]')
    .evaluateAll((links) => links.map((link) => link.getAttribute('href')))
}

async function finishedRead(page, path) {
  const response = await page.waitForResponse(
    (reply) =>
      new URL(reply.url()).pathname === path &&
      reply.request().method() === 'GET',
  )
  assert.equal(response.status(), 200)
  assert.equal(await response.finished(), null)
}

async function scanPollingStarted(page) {
  // Library and the Configuration table subscribe to this feed. Its second
  // completed read shows the first answer reached the running poll loop.
  await finishedRead(page, '/api/library/scans')
  await finishedRead(page, '/api/library/scans')
}

async function rulesStarted(page) {
  const preview = page.waitForResponse(
    (reply) =>
      new URL(reply.url()).pathname === '/api/library/rules/preview' &&
      reply.request().method() === 'POST',
  )
  const [, reply] = await Promise.all([scanPollingStarted(page), preview])
  assert.equal(reply.status(), 200)
}

async function accountStarted(page) {
  // The server omits the active Copy button. Let hydration enable it, verify
  // the actual write, and keep observing reads until its feedback clears.
  const copy = page.getByRole('button', { name: 'Copy address' })
  await copy.click()
  const copied = copy.locator('[data-shows="copied"]')
  await copied.waitFor()
  assert.equal(
    await page.evaluate(() => navigator.clipboard.readText()),
    await page.locator('.catalog-address-text').textContent(),
  )
  await copied.waitFor({ state: 'detached' })
}

async function hydrate(context, route, entryCss) {
  const page = await context.newPage()
  const errors = []
  const reads = []
  const lateEntryCss = []
  const titleRequests = []
  let released = false
  page.on('pageerror', (error) => errors.push(error.message))
  page.on('console', (message) => {
    if (message.type() === 'error') errors.push(message.text())
  })
  page.on('request', (request) => {
    const path = new URL(request.url()).pathname
    if (released && path === entryCss) lateEntryCss.push(path)
    if (titleFace.test(path) || selectedFont.test(path))
      titleRequests.push(path)
    // Cover images also use /api URLs and can start before the entry runs.
    if (
      request.method() === 'GET' &&
      path.startsWith('/api/') &&
      ['fetch', 'xhr'].includes(request.resourceType())
    ) {
      reads.push(path)
    }
  })
  let release
  const held = new Promise((done) => {
    release = done
  })
  await page.route('**/assets/main-*.js', async (request) => {
    await held
    await request.continue()
  })
  try {
    const response = await documentResponse(page, route.path, 'commit')
    assert.equal(response.headers()['cache-control'], 'private, no-store')
    const node = page.locator(route.selector).first()
    await route.content(page)
    await page.evaluate(() => document.fonts.ready.then(() => true))
    const initialTitles = (await stylesheets(page)).filter((path) =>
      titleFace.test(path),
    )
    assert.equal(initialTitles.length, route.expectTitleFace ? 1 : 0)
    await node.evaluate((element) => {
      window.firstPaintNode = element
    })
    assert.equal(await page.locator('#document-start').count(), 1)
    assert.deepEqual(reads, [], `${route.name} read APIs while entry was held`)
    const started = route.afterHydration(page)
    released = true
    release()
    await started
    await page.locator('#document-start').waitFor({ state: 'detached' })
    await route.content(page)
    await page.evaluate(() => document.fonts.ready.then(() => true))
    assert.deepEqual(
      titleRequests,
      initialTitles,
      `${route.name}: each selected title CSS must load once and replace its WOFF2 request`,
    )
    assert.deepEqual(
      (await stylesheets(page)).filter((path) => titleFace.test(path)),
      initialTitles,
    )
    assert(await node.evaluate((element) => element === window.firstPaintNode))
    assert.deepEqual(
      lateEntryCss,
      [],
      `${route.name} requested entry CSS after first paint and entry release`,
    )
    assert.equal(
      (await stylesheets(page)).filter((path) => path === entryCss).length,
      1,
      `${route.name}: hydration must retain exactly one entry stylesheet`,
    )
    assert.deepEqual(
      reads.filter((path) => route.seeded.includes(path)),
      [],
      `${route.name} repeated seeded reads`,
    )
    assert.deepEqual(errors, [], `${route.name} emitted browser errors`)
  } finally {
    release()
    await page.close()
  }
}

const browser = await chromium.launch()
try {
  const adminContext = await contextFor(browser, {
    permissions: ['clipboard-read', 'clipboard-write'],
  })
  const adminPage = await adminContext.newPage()
  await login(adminPage, admin)
  const restricted = await contextFor(browser)
  const readerPage = await restricted.newPage()
  const { fullId, emptyId, seriesInfo } = await verifyFixture(
    adminContext,
    restricted,
    readerPage,
  )
  await mkdir(artifacts, { recursive: true })

  const grid = adminPage.locator('.grid')
  await expectText(grid, volume)
  if (
    !(await adminPage.getByTestId('continue').getByText(volume).isVisible())
  ) {
    await grid.getByRole('link', { name: new RegExp(volume) }).click()
    await adminPage.waitForURL('**/read/**')
    await adminPage.locator('.reader .page-area img').first().waitFor()
    const saved = adminPage.waitForResponse(
      (response) =>
        response.request().method() === 'PUT' &&
        /^\/api\/works\/[^/]+\/progress$/.test(
          new URL(response.url()).pathname,
        ),
    )
    // Scanned comics read right-to-left. Opening alone doesn't save progress.
    await adminPage.keyboard.press('ArrowLeft')
    assert((await saved).ok(), 'The reader did not save the page turn')
    await adminPage.goto(url('/'))
  }
  await expectText(adminPage.getByTestId('continue'), volume)

  await readerPage
    .getByRole('heading', { name: 'Nothing to read yet' })
    .waitFor()
  await readerPage.goto(url(config))
  await readerPage
    .getByText("this route is an administrator's", { exact: false })
    .waitFor()

  const blocked = await contextFor(browser, { javaScriptEnabled: false })
  const blockedPage = await blocked.newPage()
  const staticEntry = await documentResponse(blockedPage, '/index.html')
  assert.equal(staticEntry.headers()['cache-control'], 'no-cache')
  assert.equal(await blockedPage.locator('#root').count(), 1)
  assert.equal(
    await blockedPage.locator('#document-start, #root > *').count(),
    0,
  )
  const template = await staticEntry.body()
  const common = ['/api/me', '/api/about', statusPath, proposalsPath]
  const libraryReads = [...common, gridPath, '/api/library/home']
  const routes = [
    {
      name: 'library',
      path: '/',
      selector: '.grid',
      expectTitleFace: multilingual,
      afterHydration: scanPollingStarted,
      async content(page) {
        await expectText(page.locator('.grid'), volume)
        if (multilingual)
          await expectText(page.locator('.grid'), multilingualTitle)
        await expectText(page.getByTestId('continue'), volume)
        await page.locator('.version-label a[href="/about"]').waitFor()
      },
      seeded: libraryReads,
    },
    {
      name: 'empty-library',
      path: `/?library=${emptyId}`,
      selector: '.empty > h2',
      expectTitleFace: false,
      afterHydration: scanPollingStarted,
      async content(page) {
        await page
          .getByRole('heading', { name: 'Nothing to read yet' })
          .waitFor({ timeout: 1500 })
        assert.equal(await page.getByText(volume, { exact: true }).count(), 0)
      },
      seeded: libraryReads,
    },
    ...(seriesInfo === undefined
      ? []
      : [
          {
            name: 'series',
            path: `/series/${seriesInfo.id}`,
            selector: '.page-back',
            expectTitleFace: seriesInfo.expectTitleFace,
            afterHydration: scanPollingStarted,
            async content(page) {
              await page
                .getByRole('heading', { level: 1, name: seriesInfo.title })
                .waitFor({ timeout: 1500 })
              assert.equal(
                (await page.locator('.page-back').textContent())?.trim(),
                'Library',
              )
              await page.locator('ul.volumes, table.editions').first().waitFor()
            },
            seeded: [...common, `${gridPath}/${seriesInfo.id}`],
          },
        ]),
    {
      name: 'proposals',
      path: '/proposals',
      selector: '.proposals',
      adminOnly: true,
      expectTitleFace: false,
      afterHydration: scanPollingStarted,
      async content(page) {
        await page
          .getByRole('heading', { level: 1, name: /\d+ open/ })
          .waitFor({ timeout: 1500 })
        await page.locator('.proposal-states').waitFor()
      },
      seeded: common,
    },
    {
      name: 'account',
      path: '/account',
      selector: '.catalog-address-text',
      expectTitleFace: false,
      afterHydration: accountStarted,
      async content(page) {
        await page
          .getByRole('heading', { name: 'API keys' })
          .waitFor({ timeout: 1500 })
        await page.getByRole('heading', { name: 'Signed in' }).waitFor()
        assert.match(
          await page.locator('.catalog-address-text').textContent(),
          /\/opds\//,
        )
      },
      seeded: [...common, '/api/keys', '/api/sessions'],
    },
    {
      name: 'about',
      path: '/about',
      selector: '.catalog-address-text',
      expectTitleFace: false,
      afterHydration: accountStarted,
      async content(page) {
        await page
          .getByRole('heading', { name: 'This build' })
          .waitFor({ timeout: 1500 })
        await page.getByRole('heading', { name: 'Formats' }).waitFor()
        assert.match(
          await page.locator('.catalog-address-text').textContent(),
          /\/opds\//,
        )
      },
      seeded: common,
    },
    {
      name: 'configuration',
      path: config,
      selector: 'table.config-table',
      adminOnly: true,
      expectTitleFace: false,
      afterHydration: scanPollingStarted,
      async content(page) {
        const table = page.locator('table.config-table')
        await expectText(table, shelf)
        await expectText(table, emptyName)
      },
      seeded: [...common, listPath],
    },
    {
      name: 'config-rules',
      path: '/config/rules',
      selector: '.rule-editor',
      adminOnly: true,
      expectTitleFace: false,
      afterHydration: rulesStarted,
      async content(page) {
        await page
          .getByRole('heading', { name: 'Rules' })
          .waitFor({ timeout: 1500 })
        await page.locator('.editor-actions').waitFor()
        await page.getByRole('heading', { name: 'Preview' }).waitFor()
      },
      seeded: [...common, rulesPath, rootsPath],
    },
    {
      name: 'config-users',
      path: '/config/users',
      selector: 'table.config-table',
      adminOnly: true,
      expectTitleFace: false,
      afterHydration: scanPollingStarted,
      async content(page) {
        const table = page.locator('table.config-table')
        await expectText(table, admin.name)
        await expectText(table, reader.name)
      },
      seeded: [...common, usersPath, listPath],
    },
    {
      name: 'config-backup',
      path: '/config/backup',
      selector: '.backup',
      adminOnly: true,
      expectTitleFace: false,
      afterHydration: scanPollingStarted,
      async content(page) {
        await page
          .getByRole('heading', { name: 'Backup' })
          .waitFor({ timeout: 1500 })
        await page.getByRole('heading', { name: 'Backups' }).waitFor()
      },
      seeded: [...common, backupsPath],
    },
    {
      name: 'config-split-editions',
      path: '/config/split-editions',
      selector: '.split-editions',
      adminOnly: true,
      expectTitleFace: false,
      afterHydration: scanPollingStarted,
      async content(page) {
        await page
          .getByRole('heading', { name: 'Split editions' })
          .waitFor({ timeout: 1500 })
        await page
          .locator('table.config-table, .split-editions p.empty')
          .first()
          .waitFor()
      },
      seeded: [...common, splitEditionsPath],
    },
  ]
  if (seriesInfo === undefined) {
    console.log(
      'series: skipped (set TAIYAKU_TEST_SERIES_ID to probe /series/:id)',
    )
  }

  // A preference cookie from the regular browser must not authorize HTML.
  const readerCookies = await restricted.cookies()
  await blocked.addCookies(
    readerCookies.filter(({ name }) => name === 'taiyaku_display'),
  )
  for (const { path } of routes) {
    await staticDocument(await documentResponse(blockedPage, path), template)
  }
  const entry = await blockedPage
    .locator('script[type="module"][src]')
    .getAttribute('src')
  assert.match(entry, /^\/assets\/main-[\w-]+\.js$/)
  await readableAsset(blocked, entry)
  const [entryCss] = await stylesheets(blockedPage)
  assert.match(entryCss, /^\/assets\/[\w-]+\.css$/)
  await readableAsset(blocked, entryCss)
  await blocked.addCookies(readerCookies)
  for (const route of routes.filter((entry) => entry.adminOnly)) {
    await staticDocument(
      await documentResponse(blockedPage, route.path),
      template,
    )
  }
  await staticDocument(
    await documentResponse(blockedPage, `/?library=${fullId}`),
    template,
  )
  await blocked.clearCookies()
  await blocked.addCookies(await adminContext.cookies())

  const failures = []
  const personalizedStyles = new Map()
  for (const route of routes) {
    const response = await documentResponse(blockedPage, route.path)
    await writeFile(
      resolve(artifacts, `${route.name}.html`),
      await response.body(),
    )
    if (expectStatic) {
      await staticDocument(response, template)
      await documentResponse(adminPage, route.path)
      await route.content(adminPage)
      console.log(`${route.name}: static document, live client content`)
      continue
    }
    try {
      await route.content(blockedPage)
      assert.equal(response.headers()['cache-control'], 'private, no-store')
      assert.equal(await blockedPage.locator('#document-start').count(), 1)
      personalizedStyles.set(route.name, await stylesheets(blockedPage))
      console.log(
        `${route.name}: personalized content with JavaScript disabled`,
      )
    } catch (error) {
      failures.push(
        new Error(`${route.name}: missing or invalid first paint`, {
          cause: error,
        }),
      )
    }
  }
  if (failures.length)
    throw new AggregateError(
      failures,
      'JavaScript-disabled document checks failed',
    )
  if (!expectStatic) {
    assert(
      readerCookies.some(({ name }) => name === 'taiyaku_display'),
      'Restricted browser did not establish presentation preferences',
    )
    for (const route of routes) {
      await hydrate(adminContext, route, entryCss)
      console.log(`${route.name}: reused initial node and skipped seeded reads`)
    }
    for (const [route, [original, ...rest]] of personalizedStyles) {
      assert.equal(
        original,
        entryCss,
        `${route}: entry stylesheet must come first`,
      )
      const count = routes.find((entry) => entry.name === route)
        ?.expectTitleFace
        ? 1
        : 0
      const [overlay] = rest.slice(count)
      assert.match(overlay, /^\/assets\/first-paint-[a-f0-9]{8}\.css$/)
      await readableAsset(blocked, overlay)
      for (const face of rest.slice(0, count)) {
        assert.match(face, titleFace)
        await readableAsset(blocked, face)
      }
    }
  }
  console.log('Signed-out, denied, asset cache and CSP checks passed')
} finally {
  await browser.close()
}
