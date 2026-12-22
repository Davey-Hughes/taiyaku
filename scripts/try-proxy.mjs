// The proxy in front of a try server. It holds the session, so that no browser has to sign in and no
// server ends another's session. docs/superpowers/specs/2026-12-21-try-server-design.md says why.
//
//   node --test scripts/try-proxy.test.mjs
import { once } from 'node:events'
import { createServer, request } from 'node:http'
import { pipeline } from 'node:stream/promises'

const LOOPBACK = '127.0.0.1'
const SESSION_COOKIE = 'taiyaku_session'

// These lines are about one connection, and the proxy has one on each side.
const HOP_BY_HOP = [
  'connection',
  'keep-alive',
  'proxy-connection',
  'te',
  'trailer',
  'transfer-encoding',
  'upgrade',
]

// Every Host the proxy answers, and the scheme a browser reaches it by.
export function hostsFor(port, tailnetName) {
  const hosts = new Map([
    [`localhost:${port}`, 'http'],
    [`${LOOPBACK}:${port}`, 'http'],
  ])
  if (tailnetName !== null) hosts.set(`${tailnetName}:${port}`, 'https')
  return hosts
}

const isSession = (cookie) => cookie.split('=', 1)[0].trim() === SESSION_COOKIE

export function signer({ upstream, name, password }) {
  const origin = `http://${LOOPBACK}:${upstream}`
  return async () => {
    const answer = await fetch(`${origin}/api/session`, {
      method: 'POST',
      // The server refuses a sign-in whose Origin is not its own.
      headers: { Origin: origin, 'Content-Type': 'application/json' },
      body: JSON.stringify({ name, password }),
    })
    const { status } = answer
    if (status !== 204) throw Object.assign(new Error(`signing in answered ${status}`), { status })
    const cookie = answer.headers.getSetCookie().find(isSession)
    if (cookie === undefined) throw new Error('signing in set no session cookie')
    const [pair] = cookie.split(';', 1)
    return pair.slice(pair.indexOf('=') + 1)
  }
}

// A message's header lines as [name, value], repeated ones included, without those for one connection.
function linesOf({ headers, rawHeaders }) {
  const dropped = new Set([...HOP_BY_HOP, ...(headers.connection ?? '').toLowerCase().split(/[\s,]+/)])
  // Without its length, what is left of a body would be read as the next request.
  dropped.delete('content-length')
  const lines = []
  for (let i = 0; i < rawHeaders.length; i += 2) {
    if (!dropped.has(rawHeaders[i].toLowerCase())) lines.push([rawHeaders[i], rawHeaders[i + 1]])
  }
  return lines
}

const without = (lines, ...names) => lines.filter(([name]) => !names.includes(name.toLowerCase()))

const hasBody = ({ headers }) => 'transfer-encoding' in headers || Number(headers['content-length'] ?? 0) > 0

function requestLines(req, scheme, token) {
  // The server reads the first X-Forwarded-Host and no repeated X-Forwarded-Proto. Node has answered
  // the browser's own Expect.
  const lines = without(linesOf(req), 'x-forwarded-host', 'x-forwarded-proto', 'expect')
  lines.push(['X-Forwarded-Host', req.headers.host], ['X-Forwarded-Proto', scheme])
  if ('transfer-encoding' in req.headers) lines.push(['Transfer-Encoding', 'chunked'])
  if (hasBody(req)) lines.push(['Expect', '100-continue'])
  if (token === null) return lines
  const others = (req.headers.cookie ?? '').split(';').map((cookie) => cookie.trim())
  const cookies = [
    `${SESSION_COOKIE}=${token}`,
    ...others.filter((cookie) => cookie !== '' && !isSession(cookie)),
  ]
  // One line, because the server reads no second one.
  return [...without(lines, 'cookie'), ['Cookie', cookies.join('; ')]]
}

const answerLines = (answer, ours) =>
  linesOf(answer).filter(([name, value]) => !(ours && name.toLowerCase() === 'set-cookie' && isSession(value)))

// A body goes to the server as it comes, so a request that had one cannot be sent again.
const isRepeatable = (req) => (req.method === 'GET' || req.method === 'HEAD') && !hasBody(req)

// The server locks an account out after ten refused sign-ins, and a restart does not end that. So a
// refusal stands for as long as the proxy runs, and only a server that was away or broken is asked again.
const isRefusal = ({ status }) => status !== undefined && status < 500

function reasonOf(error) {
  const { message } = error.cause ?? error
  if (!isRefusal(error)) return message
  return `${message}; stop the try server and start it again with --fresh, which takes a new copy of the library`
}

const refuse = (res, status, why) =>
  res.writeHead(status, { 'Content-Type': 'text/plain; charset=utf-8' }).end(`try server: ${why}\n`)

// `hosts` is what `hostsFor` gives and `signIn` what `signer` gives, or null to leave sessions to the browser.
export async function startProxy({ port, upstream, hosts, signIn }) {
  // The promise of a token, so that requests which need one at the same time wait for the same one.
  let session = null

  // A late 401 to an old session must not end the one that replaced it.
  function forget(ended) {
    if (session === ended) session = null
  }

  function currentSession() {
    if (session === null) {
      const opening = signIn()
      opening.catch((error) => {
        if (!isRefusal(error)) forget(opening)
      })
      session = opening
    }
    return session
  }

  // Resolves once the server's answer begins.
  function send(req, res, lines) {
    const { promise, resolve, reject } = Promise.withResolvers()
    const { method, url: path } = req
    // A connection for each request: one kept open can close just as a POST goes out on it.
    const sent = request({ host: LOOPBACK, port: upstream, agent: false, method, path, headers: lines.flat() })
    sent.on('response', resolve)
    sent.on('error', reject)
    res.on('close', () => sent.destroy())
    // A browser reads the answer once its upload is done, so what the server left unread is read here.
    sent.on('close', () => req.resume())
    // The server can answer without reading the body, and then closes: a write that fails on that loses
    // the answer. So a body waits until the server asks for it.
    // `pipeline` would close the browser's connection when `sent` fails, and the answer with it.
    if (hasBody(req)) sent.once('continue', () => req.pipe(sent))
    else sent.end()
    return promise
  }

  async function pass(req, res) {
    const given = req.headersDistinct.host ?? []
    // A page that rebinds its own name to loopback still sends that name, and must not be signed in.
    if (given.length !== 1 || !hosts.has(given[0])) return refuse(res, 403, 'it does not answer to this host')
    const ours = signIn !== null && !('authorization' in req.headers)
    let answer
    for (let left = isRepeatable(req) ? 2 : 1; left > 0; left--) {
      const held = ours ? currentSession() : null
      const token = await held
      if (res.destroyed) return
      answer = await send(req, res, requestLines(req, hosts.get(given[0]), token))
      if (!ours || answer.statusCode !== 401) break
      forget(held)
      if (left > 1) answer.resume()
    }
    res.writeHead(answer.statusCode, answer.statusMessage, answerLines(answer, ours).flat())
    await pipeline(answer, res)
  }

  // Node's limit on how long a request may take to arrive would cut a long upload off.
  const server = createServer({ requestTimeout: 0 }, (req, res) => {
    pass(req, res).catch((error) => {
      if (res.headersSent) res.destroy()
      else if (!res.destroyed) refuse(res, 502, reasonOf(error))
    })
  })
  server.listen(port, LOOPBACK)
  await once(server, 'listening')
  return server
}
