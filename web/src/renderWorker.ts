import { stdin, stdout } from 'node:process'
import { type DocumentStart, isDocumentStart } from './documentStart'
import { documentTitleOrder, renderDocument } from './renderDocument'

declare const __RENDER_PROTOCOL_VERSION__: number
declare const __RENDER_BUILD_ID__: string

const MAX_SEED = 4 * 1024 * 1024
const MAX_REPLY = 8 * 1024 * 1024
const MAX_ID_LENGTH = 20
const REQUEST_OVERHEAD = '{"id":"","seed":}'.length
const REPLY_ID_OVERHEAD = '"id":"",'.length
const MAX_REQUEST = MAX_SEED + REQUEST_OVERHEAD + MAX_ID_LENGTH
const decoder = new TextDecoder('utf-8', { fatal: true })

function send(line: string): Promise<void> {
  return new Promise((resolve, reject) => {
    stdout.write(`${line}\n`, (error) => (error ? reject(error) : resolve()))
  })
}

async function reply(frame: Uint8Array): Promise<string> {
  const request = JSON.parse(decoder.decode(frame)) as {
    id?: unknown
    seed?: DocumentStart | null
  } | null
  const id = request?.id
  // Without a valid ID there is no safe reply on this stream.
  if (
    typeof id !== 'string' ||
    id.length > MAX_ID_LENGTH ||
    !/^[0-9]+$/.test(id)
  ) {
    throw new Error('invalid job ID')
  }
  if (frame.length > MAX_SEED + REQUEST_OVERHEAD + id.length) {
    throw new Error('oversized seed')
  }
  if (!isDocumentStart(request?.seed)) {
    return JSON.stringify({ id, error: 'invalid_seed' })
  }
  try {
    const titleOrder =
      request.seed.page === 'library'
        ? documentTitleOrder(request.seed)
        : undefined
    const line = JSON.stringify({
      id,
      html: await renderDocument(request.seed, titleOrder),
      titleOrder,
    })
    return Buffer.byteLength(line) <= MAX_REPLY + REPLY_ID_OVERHEAD + id.length
      ? line
      : JSON.stringify({ id, error: 'reply_too_large' })
  } catch {
    return JSON.stringify({ id, error: 'render_failed' })
  }
}

async function run() {
  await send(
    JSON.stringify({
      version: __RENDER_PROTOCOL_VERSION__,
      buildId: __RENDER_BUILD_ID__,
    }),
  )
  const frame = Buffer.allocUnsafe(MAX_REQUEST)
  let length = 0
  for await (const chunk of stdin as AsyncIterable<Buffer>) {
    let start = 0
    while (start < chunk.length) {
      const newline = chunk.indexOf(10, start)
      const end = newline === -1 ? chunk.length : newline
      if (length + end - start > MAX_REQUEST) throw new Error('oversized frame')
      chunk.copy(frame, length, start, end)
      length += end - start
      if (newline === -1) break
      await send(await reply(frame.subarray(0, length)))
      length = 0
      start = end + 1
    }
  }
  if (length !== 0) throw new Error('truncated frame')
}

void run().catch(() => {
  process.exitCode = 1
})
