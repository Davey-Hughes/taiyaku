import { revalidateResponse } from './api'

const PRELOAD_TTL_MS = 30_000

interface Candidate {
  tag: string
  body: Promise<Blob | undefined>
}

interface Opening {
  controller: AbortController
  isLive: () => boolean
  resolve: (body: Blob | Response | undefined) => void
  reject: (error: unknown) => void
}

interface Preload {
  work: string
  controller: AbortController
  expiresAt: number
  timer: ReturnType<typeof setTimeout>
  candidate?: Candidate
  opening?: Opening
}

let current: Preload | undefined

export function bookUrl(work: string): string {
  return `/api/works/${encodeURIComponent(work)}/book`
}

export function preloadBook(work: string): void {
  if (current?.work === work && isUsable(current)) return
  clearBookPreload()

  const entry: Preload = {
    work,
    controller: new AbortController(),
    expiresAt: Date.now() + PRELOAD_TTL_MS,
    timer: setTimeout(() => {
      if (current === entry) clearBookPreload()
    }, PRELOAD_TTL_MS),
  }
  current = entry
  void download(entry)
}

export function takeBookPreload(
  work: string,
  isLive: () => boolean,
): Promise<Blob | Response | undefined> | undefined {
  const entry = current
  if (!entry || entry.work !== work || !isUsable(entry) || entry.opening) return

  // Keep the slot through validation and drain so expiry or abandonment can
  // wake the opening even if either fetch ignores abort.
  return new Promise((resolve, reject) => {
    const opening = {
      controller: new AbortController(),
      isLive,
      resolve,
      reject,
    }
    entry.opening = opening
    if (entry.candidate) void authorize(entry, entry.candidate, opening)
  })
}

/** Invalidate bytes; a waiting opening may fall back to the normal read. */
export function clearBookPreload(work?: string): void {
  discard(work, false)
}

/** Abandon an opening or session, including any opening waiting on bytes. */
export function leaveBookPreload(work?: string): void {
  discard(work, true)
}

export function leaveOtherBookPreload(work: string): void {
  if (current && current.work !== work) leaveBookPreload()
}

function discard(work: string | undefined, abandoned: boolean): void {
  const entry = current
  if (!entry || (work !== undefined && entry.work !== work)) return
  detach(entry)
  entry.controller.abort()
  entry.opening?.controller.abort()
  if (abandoned) entry.opening?.reject(entry.controller.signal.reason)
  else entry.opening?.resolve(undefined)
}

function detach(entry: Preload): void {
  current = undefined
  clearTimeout(entry.timer)
}

function isUsable(entry: Preload): boolean {
  if (current !== entry) return false
  // An inactive tab can delay the expiry timer past the deadline.
  if (Date.now() < entry.expiresAt) return true
  clearBookPreload()
  return false
}

async function download(entry: Preload): Promise<void> {
  try {
    // A speculative 401 may belong to an earlier cookie. Only foreground
    // reads can tell the Gate the current session has expired.
    const response = await fetch(bookUrl(entry.work), {
      priority: 'low',
      signal: entry.controller.signal,
    })
    if (!isUsable(entry)) return
    // The book endpoint can return an incomplete document without a validator.
    const tag = response.ok && response.headers.get('etag')
    if (!tag) {
      clearBookPreload()
      return
    }

    const body = response.blob().catch(() => undefined)
    const candidate = { tag, body }
    entry.candidate = candidate
    if (entry.opening) void authorize(entry, candidate, entry.opening)
    if ((await body) === undefined && isUsable(entry) && !entry.opening)
      clearBookPreload()
  } catch {
    if (isUsable(entry)) clearBookPreload()
  }
}

async function authorize(
  entry: Preload,
  { tag, body }: Candidate,
  opening: Opening,
): Promise<void> {
  const isCurrent = () => isUsable(entry) && opening.isLive()
  try {
    if (!isCurrent())
      throw new DOMException('The book opening was abandoned', 'AbortError')
    // The current cookie may name a different viewer. The server checks
    // their access and selects their editions before it compares the tag.
    const response = await revalidateResponse(
      bookUrl(entry.work),
      tag,
      opening.controller.signal,
      isCurrent,
    )
    const unchanged = response.status === 304
    const same = unchanged && response.headers.get('etag') === tag
    let result: Blob | Response | undefined = response
    if (unchanged) result = same ? await body : undefined
    if (!isCurrent())
      throw new DOMException('The book opening was abandoned', 'AbortError')
    detach(entry)
    if (!same) entry.controller.abort()
    opening.resolve(result)
  } catch (error) {
    if (current !== entry) return
    detach(entry)
    entry.controller.abort()
    opening.controller.abort()
    opening.reject(error)
  }
}
