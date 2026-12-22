// Tests for scripts/try-proxy.mjs, run as `node --test` (node's own runner, no install).
// The proxy runs in this process, between a stand-in server that records what reaches it and a client
// that writes its header lines itself: `fetch` would refuse to send most of the lines tested here.
import assert from 'node:assert/strict'
import { once } from 'node:events'
import { Agent, createServer, request } from 'node:http'
import { afterEach, describe, test } from 'node:test'
import { setTimeout as sleep } from 'node:timers/promises'
import { hostsFor, signer, startProxy } from './try-proxy.mjs'

const TAILNET = 'desk.example'
const PART = Buffer.alloc(64 * 1024, 'p')
// More than the sockets hold, so it is still being sent when an early answer comes.
const UPLOAD = Buffer.alloc(32 * 1024 * 1024)

const servers = []

afterEach(async () => {
  for (const server of servers.splice(0)) {
    server.closeAllConnections()
    if (server.listening) await new Promise((done) => server.close(done))
  }
})

// A server that records each request as it arrives, then leaves it to `answer`.
async function standIn(answer) {
  const requests = []
  const server = createServer((req, res) => {
    requests.push({ method: req.method, url: req.url, headers: req.headersDistinct })
    answer(req, res)
  })
  servers.push(server)
  await once(server.listen(0, '127.0.0.1'), 'listening')
  return { port: server.address().port, requests }
}

// The port is only known once the proxy listens, so its hosts are filled in after that.
async function proxyTo(upstream, signIn = async () => 'ours') {
  const hosts = new Map()
  const server = await startProxy({ port: 0, upstream, hosts, signIn })
  servers.push(server)
  const { port } = server.address()
  for (const [host, scheme] of hostsFor(port, TAILNET)) hosts.set(host, scheme)
  return port
}

// `lines` is pairs of a name and a value, so a name can be repeated and keeps its letter case.
function open(
  port,
  { method = 'GET', path = '/', host = `localhost:${port}`, lines = [], agent = false } = {},
) {
  return request({ host: '127.0.0.1', port, method, path, agent, headers: [['Host', host], ...lines].flat() })
}

async function read(stream) {
  const chunks = []
  for await (const chunk of stream) chunks.push(chunk)
  return Buffer.concat(chunks).toString()
}

async function ask(port, { body, ...rest } = {}) {
  const sent = open(port, rest)
  sent.end(body)
  const [answer] = await once(sent, 'response')
  return { status: answer.statusCode, headers: answer.headersDistinct, body: await read(answer) }
}

const cookiesOf = (request) =>
  Object.fromEntries(
    (request.headers.cookie ?? []).flatMap((line) => line.split('; ')).map((pair) => pair.split('=')),
  )

// Signs in as t1, t2 and so on, and counts.
function counted() {
  const signIn = async () => `t${++signIn.count}`
  signIn.count = 0
  return signIn
}

// Sends a body on a connection it keeps, as a browser does, and resolves when all of it has been taken.
async function upload(port, lines = []) {
  const agent = new Agent({ keepAlive: true })
  const length = ['Content-Length', String(UPLOAD.length)]
  const sent = open(port, { method: 'PUT', agent, lines: [length, ...lines] })
  const both = Promise.all([once(sent, 'response'), once(sent, 'finish')])
  sent.end(UPLOAD)
  const [[answer]] = await both
  const body = await read(answer)
  agent.destroy()
  return { status: answer.statusCode, body }
}

// A port that nothing listens on.
async function deadPort() {
  const server = createServer()
  await once(server.listen(0, '127.0.0.1'), 'listening')
  const { port } = server.address()
  await new Promise((done) => server.close(done))
  return port
}

describe('hostsFor', () => {
  test('gives this machine http and the tailnet name https', () => {
    assert.deepEqual(
      [...hostsFor(4500, TAILNET)],
      [
        ['localhost:4500', 'http'],
        ['127.0.0.1:4500', 'http'],
        ['desk.example:4500', 'https'],
      ],
    )
  })

  test('leaves the tailnet out when there is no name', () => {
    assert.deepEqual([...hostsFor(4500, null).keys()], ['localhost:4500', '127.0.0.1:4500'])
  })
})

describe('signer', { timeout: 30_000 }, () => {
  test('returns the token of the session it opened', async () => {
    let sent
    const { port, requests } = await standIn(async (req, res) => {
      sent = JSON.parse(await read(req))
      res.writeHead(204, { 'Set-Cookie': ['x=1', 'taiyaku_session=abc; HttpOnly; Path=/'] }).end()
    })
    assert.equal(await signer({ upstream: port, name: 'reader', password: 'pw' })(), 'abc')
    assert.deepEqual(sent, { name: 'reader', password: 'pw' })
    assert.equal(`${requests[0].method} ${requests[0].url}`, 'POST /api/session')
    assert.deepEqual(requests[0].headers['content-type'], ['application/json'])
    assert.deepEqual(requests[0].headers.origin, [`http://127.0.0.1:${port}`])
    assert.deepEqual(requests[0].headers.host, [`127.0.0.1:${port}`])
  })

  test('throws with the status of a refusal', async () => {
    const { port } = await standIn((_req, res) => res.writeHead(429).end('later'))
    await assert.rejects(signer({ upstream: port, name: 'reader', password: 'no' })(), /429/)
  })
})

describe('the proxy', { timeout: 30_000 }, () => {
  test("replaces another server's session and keeps the other cookies", async () => {
    const { port, requests } = await standIn((_req, res) => res.end())
    const proxy = await proxyTo(port)
    await ask(proxy, { lines: [['Cookie', 'taiyaku_display=d; taiyaku_session=other']] })
    await ask(proxy, {
      lines: [
        ['Cookie', 'taiyaku_session=other; taiyaku_session_note=n'],
        ['cookie', 'x=1'],
      ],
    })
    await ask(proxy)
    assert.deepEqual(requests.map(cookiesOf), [
      { taiyaku_session: 'ours', taiyaku_display: 'd' },
      { taiyaku_session: 'ours', taiyaku_session_note: 'n', x: '1' },
      { taiyaku_session: 'ours' },
    ])
    // The server reads the first Cookie line alone.
    assert.deepEqual(
      requests.map((request) => request.headers.cookie.length),
      [1, 1, 1],
    )
  })

  test('keeps the session cookie out of the answer', async () => {
    const lines = ['taiyaku_session=ours; HttpOnly; Path=/', 'x=1']
    const { port } = await standIn((_req, res) => res.writeHead(200, { 'Set-Cookie': lines }).end())
    const { headers } = await ask(await proxyTo(port))
    assert.deepEqual(headers['set-cookie'], ['x=1'])
  })

  test('leaves a request with its own credentials alone', async () => {
    const signIn = counted()
    const { port, requests } = await standIn((_req, res) => res.writeHead(401).end())
    const proxy = await proxyTo(port, signIn)
    const { status } = await ask(proxy, {
      lines: [
        ['Authorization', 'Basic abc'],
        ['Cookie', 'taiyaku_session=other'],
      ],
    })
    assert.equal(status, 401)
    assert.equal(requests.length, 1)
    assert.deepEqual(requests[0].headers.authorization, ['Basic abc'])
    assert.deepEqual(requests[0].headers.cookie, ['taiyaku_session=other'])
    assert.equal(signIn.count, 0)
  })

  test('refuses a host it was not given', async () => {
    const signIn = counted()
    const { port, requests } = await standIn((_req, res) => res.end('private'))
    const proxy = await proxyTo(port, signIn)
    const evil = `evil.example:${proxy}`
    const attempts = [
      { host: evil },
      { host: evil, method: 'POST', path: '/api/session', body: 'x', lines: [['Content-Length', '1']] },
      { host: evil, method: 'DELETE', path: '/api/works/1' },
      { host: evil, lines: [['Authorization', 'Basic abc']] },
      { host: evil, lines: [['X-Forwarded-Host', `localhost:${proxy}`]] },
      { host: 'localhost' },
      { host: `localhost:${proxy + 1}` },
      { lines: [['Host', evil]] },
    ]
    for (const attempt of attempts) {
      const { status, body } = await ask(proxy, attempt)
      assert.equal(status, 403, JSON.stringify(attempt))
      assert.doesNotMatch(body, /private/)
    }
    assert.equal(requests.length, 0)
    assert.equal(signIn.count, 0)
  })

  test('says which origin the browser used', async () => {
    const { port, requests } = await standIn((_req, res) => res.end())
    const proxy = await proxyTo(port)
    const lines = [
      ['X-Forwarded-Proto', 'gopher'],
      ['x-forwarded-proto', 'gopher'],
      ['X-FORWARDED-PROTO', 'ftp'],
      ['X-Forwarded-Host', 'evil.example'],
      ['x-forwarded-HOST', 'other.example'],
      ['Origin', 'https://elsewhere.example'],
      ['X-Forwarded-For', '10.0.0.1'],
      ['X-Forwarded-For', '10.0.0.2'],
    ]
    const cases = [
      [`desk.example:${proxy}`, 'https'],
      [`localhost:${proxy}`, 'http'],
      [`127.0.0.1:${proxy}`, 'http'],
    ]
    for (const [host, scheme] of cases) {
      await ask(proxy, { host, lines })
      const { headers } = requests.at(-1)
      assert.deepEqual(headers['x-forwarded-proto'], [scheme])
      assert.deepEqual(headers['x-forwarded-host'], [host])
      assert.deepEqual(headers.host, [host])
      assert.deepEqual(headers.origin, ['https://elsewhere.example'])
      assert.deepEqual(headers['x-forwarded-for'], ['10.0.0.1', '10.0.0.2'])
    }
  })

  describe('signs in again when its session has ended', () => {
    // Answers 200 to the sessions still open, and 401 to any other.
    const sessions = (live) => (req, res) =>
      res.writeHead(live.has(cookiesOf({ headers: req.headersDistinct }).taiyaku_session) ? 200 : 401).end()

    test('a GET or HEAD is sent once more', async () => {
      for (const method of ['GET', 'HEAD']) {
        const signIn = counted()
        const { port, requests } = await standIn(sessions(new Set(['t2'])))
        const { status } = await ask(await proxyTo(port, signIn), { method, path: '/page?n=1' })
        assert.equal(status, 200)
        assert.equal(signIn.count, 2)
        assert.deepEqual(
          requests.map(({ method, url }) => [method, url]),
          [
            [method, '/page?n=1'],
            [method, '/page?n=1'],
          ],
        )
      }
    })

    test('a second refusal is passed on, and that session forgotten too', async () => {
      const signIn = counted()
      const { port, requests } = await standIn(sessions(new Set(['t3'])))
      const proxy = await proxyTo(port, signIn)
      assert.equal((await ask(proxy)).status, 401)
      assert.equal(requests.length, 2)
      assert.equal((await ask(proxy)).status, 200)
      // Had the second session been kept, this GET would have been refused once more and sent again.
      assert.equal(requests.length, 3)
      assert.equal(signIn.count, 3)
    })

    test('any other request gets the 401, and the next one a new session', async () => {
      const signIn = counted()
      const { port, requests } = await standIn(sessions(new Set(['t2'])))
      const proxy = await proxyTo(port, signIn)
      const post = { method: 'POST', body: 'x', lines: [['Content-Length', '1']] }
      assert.equal((await ask(proxy, post)).status, 401)
      assert.equal(requests.length, 1)
      // A POST again, because a GET would recover by itself from a session that was kept.
      assert.equal((await ask(proxy, post)).status, 200)
      assert.equal(signIn.count, 2)
    })

    test('a GET with a body gets the 401, since its body is gone', async () => {
      const { port, requests } = await standIn(sessions(new Set(['t2'])))
      const proxy = await proxyTo(port, counted())
      assert.equal((await ask(proxy, { body: 'x', lines: [['Content-Length', '1']] })).status, 401)
      assert.equal(requests.length, 1)
    })

    test('ten requests at once share one sign-in', async () => {
      const signIn = counted()
      const { port, requests } = await standIn(sessions(new Set(['t1'])))
      const proxy = await proxyTo(port, signIn)
      const answers = await Promise.all(Array.from({ length: 10 }, () => ask(proxy)))
      assert.deepEqual(
        answers.map(({ status }) => status),
        Array(10).fill(200),
      )
      assert.equal(requests.length, 10)
      assert.equal(signIn.count, 1)
    })

    test('a late 401 to the old session does not end the new one', async () => {
      const signIn = counted()
      const arrived = Promise.withResolvers()
      const late = Promise.withResolvers()
      const { port } = await standIn(async (req, res) => {
        const old = req.headers.cookie === 'taiyaku_session=t1'
        if (old && req.url === '/late') {
          arrived.resolve()
          await late.promise
        }
        res.writeHead(old ? 401 : 200).end()
      })
      const proxy = await proxyTo(port, signIn)
      const slow = ask(proxy, { path: '/late' })
      await arrived.promise
      assert.equal((await ask(proxy)).status, 200)
      late.resolve()
      assert.equal((await slow).status, 200)
      assert.equal(signIn.count, 2)
    })

    test('a sign-in that failed is tried again by the next request', async () => {
      const account = { name: 'reader', password: 'pw' }
      const broken = await standIn((_req, res) => res.writeHead(503).end())
      const { port, requests } = await standIn(sessions(new Set(['t1'])))
      const outcomes = [
        signer({ upstream: await deadPort(), ...account }),
        signer({ upstream: broken.port, ...account }),
        async () => 't1',
      ]
      const proxy = await proxyTo(port, () => outcomes.shift()())
      for (const why of [/ECONNREFUSED/, /503/]) {
        const { status, body } = await ask(proxy)
        assert.equal(status, 502)
        assert.match(body, why)
        assert.doesNotMatch(body, /--fresh/)
      }
      assert.equal(requests.length, 0)
      assert.equal((await ask(proxy)).status, 200)
    })

    test('a sign-in the server refused is not tried again', async () => {
      for (const refusal of [401, 429]) {
        const { port, requests } = await standIn((_req, res) => res.writeHead(refusal).end())
        const proxy = await proxyTo(port, signer({ upstream: port, name: 'reader', password: 'no' }))
        for (let i = 0; i < 3; i++) {
          const { status, body } = await ask(proxy)
          assert.equal(status, 502)
          assert.match(body, new RegExp(`${refusal}.*--fresh`))
        }
        assert.deepEqual(
          requests.map(({ url }) => url),
          ['/api/session'],
        )
      }
    })
  })

  test('drops the upstream request when the browser goes away', async () => {
    const closed = Promise.withResolvers()
    const { port } = await standIn((_req, res) => {
      res.on('close', () => closed.resolve(res.writableFinished))
      res.write(PART)
    })
    const sent = open(await proxyTo(port)).end()
    const [answer] = await once(sent, 'response')
    await once(answer, 'data')
    sent.destroy()
    assert.equal(await closed.promise, false)
  })

  test('drops the upstream request when the browser goes away before the answer', async () => {
    const arrived = Promise.withResolvers()
    const closed = Promise.withResolvers()
    const { port } = await standIn((_req, res) => {
      res.on('close', closed.resolve)
      arrived.resolve()
    })
    const sent = open(await proxyTo(port)).end()
    sent.on('error', () => {})
    await arrived.promise
    sent.destroy()
    await closed.promise
  })

  test('drops the upstream request when the browser goes away before its body is asked for', async () => {
    const arrived = Promise.withResolvers()
    const closed = Promise.withResolvers()
    const { port } = await standIn(() => {})
    servers.at(-1).on('checkContinue', (_req, res) => {
      res.on('close', closed.resolve)
      arrived.resolve()
    })
    const sent = open(await proxyTo(port), { method: 'PUT', lines: [['Content-Length', '1']] })
    sent.on('error', () => {})
    sent.write('x')
    await arrived.promise
    sent.destroy()
    await closed.promise
  })

  test('sends nothing when the browser goes away during the sign-in', async () => {
    const started = Promise.withResolvers()
    const token = Promise.withResolvers()
    const { port, requests } = await standIn((_req, res) => res.end())
    let connections = 0
    servers.at(-1).on('connection', () => connections++)
    const proxy = await proxyTo(port, () => {
      started.resolve()
      return token.promise
    })
    const gone = Promise.withResolvers()
    servers.at(-1).once('connection', (socket) => socket.once('close', gone.resolve))
    const sent = open(proxy).end()
    sent.on('error', () => {})
    await started.promise
    sent.destroy()
    await gone.promise
    token.resolve('ours')
    assert.equal((await ask(proxy, { path: '/next' })).status, 200)
    assert.deepEqual(
      requests.map(({ url }) => url),
      ['/next'],
    )
    assert.equal(connections, 1)
  })

  test('breaks an upload off when the browser goes away', async () => {
    const arrived = Promise.withResolvers()
    const ended = Promise.withResolvers()
    const { port } = await standIn((req) => {
      req.once('data', arrived.resolve)
      req.on('end', () => ended.resolve('whole'))
      req.on('error', () => ended.resolve('broken'))
    })
    const sent = open(await proxyTo(port), { method: 'POST', lines: [['Transfer-Encoding', 'chunked']] })
    sent.on('error', () => {})
    sent.write(PART)
    await arrived.promise
    sent.destroy()
    assert.equal(await ended.promise, 'broken')
  })

  test('breaks the answer off when the server dies halfway', async () => {
    for (const headers of [{ 'Content-Length': 2 * PART.length }, {}]) {
      const { port } = await standIn((_req, res) => {
        res.writeHead(200, headers)
        res.write(PART, () => res.destroy())
      })
      await assert.rejects(ask(await proxyTo(port)), { code: 'ECONNRESET' })
    }
  })

  test('passes each part of a body on as it comes', async () => {
    const parts = Promise.withResolvers()
    const { port } = await standIn(async (req, res) => {
      const [first] = await once(req, 'data')
      res.write(first)
      parts.resolve(res)
      req.on('data', (chunk) => res.write(chunk))
    })
    const sent = open(await proxyTo(port), { method: 'PUT', lines: [['Transfer-Encoding', 'chunked']] })
    sent.write('one')
    const [answer] = await once(sent, 'response')
    assert.equal(String((await once(answer, 'data'))[0]), 'one')
    sent.write('two')
    assert.equal(String((await once(answer, 'data'))[0]), 'two')
    ;(await parts.promise).end('three')
    assert.equal(String((await once(answer, 'data'))[0]), 'three')
    sent.destroy()
  })

  test('frames a body as it came, and passes no line meant for one connection', async () => {
    const bodies = []
    const answered = { Connection: 'X-Hop', 'X-Hop': '1', 'Keep-Alive': 'timeout=9', 'X-End': '1' }
    const { port, requests } = await standIn(async (req, res) => {
      bodies.push(await read(req))
      res.writeHead(200, answered).end('answer')
    })
    const proxy = await proxyTo(port)
    const hop = [
      ['Connection', 'keep-alive, X-Hop, Content-Length'],
      ['X-Hop', '1'],
      ['Keep-Alive', 'timeout=9'],
      ['TE', 'trailers'],
      ['X-End', '1'],
    ]
    const framings = [
      ['Content-Length', '4'],
      ['Transfer-Encoding', 'chunked'],
    ]
    for (const method of ['POST', 'DELETE']) {
      for (const framing of framings) {
        const { headers, body } = await ask(proxy, { method, body: 'body', lines: [...hop, framing] })
        assert.equal(body, 'answer')
        assert.deepEqual([headers['x-hop'], headers['x-end']], [undefined, ['1']])
        assert.notDeepEqual(headers['keep-alive'], ['timeout=9'])
        const { headers: sent } = requests.at(-1)
        assert.deepEqual(sent[framing[0].toLowerCase()], [framing[1]])
        assert.deepEqual([sent['x-hop'], sent['keep-alive'], sent.te], [undefined, undefined, undefined])
        assert.deepEqual(sent['x-end'], ['1'])
      }
    }
    assert.deepEqual(bodies, ['body', 'body', 'body', 'body'])
  })

  test('answers HEAD, 204 and 304 without a body, and keeps the connection', async () => {
    const { port } = await standIn((req, res) => {
      const status = Number(req.url.slice(1))
      res.writeHead(status, status === 204 ? {} : { 'Content-Length': 5 }).end('hello')
    })
    const proxy = await proxyTo(port)
    const agent = new Agent({ keepAlive: true, maxSockets: 1 })
    const connections = []
    servers.at(-1).on('connection', (socket) => connections.push(socket))
    const asked = [
      ['HEAD', '/200'],
      ['GET', '/204'],
      ['GET', '/304'],
      ['GET', '/200'],
    ]
    const answers = []
    for (const [method, path] of asked) {
      const { status, headers, body } = await ask(proxy, { method, path, agent })
      answers.push([status, headers['content-length']?.[0], headers['transfer-encoding'], body])
    }
    agent.destroy()
    assert.deepEqual(answers, [
      [200, '5', undefined, ''],
      [204, undefined, undefined, ''],
      [304, '5', undefined, ''],
      [200, '5', undefined, 'hello'],
    ])
    assert.equal(connections.length, 1)
  })

  test('adds nothing under --login', async () => {
    const lines = ['taiyaku_session=theirs; HttpOnly; Path=/', 'x=1']
    const { port, requests } = await standIn((_req, res) => res.writeHead(401, { 'Set-Cookie': lines }).end())
    const proxy = await proxyTo(port, null)
    const cookie = 'taiyaku_display=d; taiyaku_session=mine'
    const { status, headers } = await ask(proxy, { lines: [['Cookie', cookie]] })
    assert.equal(status, 401)
    assert.deepEqual(headers['set-cookie'], lines)
    await ask(proxy)
    assert.deepEqual(
      requests.map((request) => request.headers.cookie),
      [[cookie], undefined],
    )
  })

  test('says when its port is taken', async () => {
    const { port } = await standIn(() => {})
    const taken = startProxy({ port, upstream: port, hosts: new Map(), signIn: null })
    await assert.rejects(taken, { code: 'EADDRINUSE' })
  })

  test('answers 502 when the server is not there', async () => {
    assert.equal((await ask(await proxyTo(await deadPort()))).status, 502)
  })

  test('reads the rest of an upload whose answer came early', async () => {
    const dying = await standIn((req) => req.once('data', () => req.socket.destroy()))
    for (const port of [await deadPort(), dying.port]) {
      assert.equal((await upload(await proxyTo(port, null))).status, 502)
    }
  })

  test('sends no body to a server that answers without it', async () => {
    const signIn = counted()
    const early = []
    const expected = []
    const { port } = await standIn((_req, res) => res.end())
    // Refuses the first session as `serve` does: it reads nothing and closes.
    servers.at(-1).on('checkContinue', async (req, res) => {
      expected.push(req.headersDistinct.expect)
      if (req.headers.cookie === 'taiyaku_session=t1') {
        // Long enough for a body that did not wait to arrive.
        await sleep(50)
        early.push(req.readableLength)
        res.writeHead(401, { Connection: 'close' }).end()
      } else {
        res.writeContinue()
        res.end(String((await read(req)).length))
      }
    })
    const proxy = await proxyTo(port, signIn)
    assert.equal((await upload(proxy)).status, 401)
    assert.deepEqual(early, [0])
    // The proxy has answered a browser's own Expect by itself, in whatever letter case it came.
    for (const lines of [[], [['expect', '100-Continue']]]) {
      assert.deepEqual(await upload(proxy, lines), { status: 200, body: String(UPLOAD.length) })
    }
    assert.equal(signIn.count, 2)
    assert.deepEqual(expected, Array(3).fill(['100-continue']))
  })

  test('waits for nothing when there is no body', async () => {
    const { port, requests } = await standIn((_req, res) => res.end())
    // Never asks for a body, so a request that waited for that would hang.
    servers.at(-1).on('checkContinue', () => {})
    const proxy = await proxyTo(port)
    const bodiless = [
      {},
      { method: 'HEAD' },
      { method: 'DELETE' },
      { method: 'POST', lines: [['Content-Length', '0']] },
      { lines: [['Expect', '100-continue']] },
    ]
    for (const each of bodiless) assert.equal((await ask(proxy, each)).status, 200)
    assert.deepEqual(
      requests.map(({ headers }) => headers.expect),
      Array(bodiless.length).fill(undefined),
    )
  })
})
