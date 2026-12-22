import { afterEach, expect, it, vi } from 'vitest'
import { syncDocumentPreferences } from '../src/documentPreferences'
import {
  COLLAPSE_PREF_ID,
  collapsedGroups,
  setGroupCollapsed,
} from '../src/sidebarGroups'
import { fakeStorage } from './support/storage'

const KEY = `taiyaku.prefs.${COLLAPSE_PREF_ID}`

/** A browser whose store holds `stored`; hands back the last cookie written. */
function browser(
  stored?: unknown,
  origin = 'https://books.example',
): () => Record<string, unknown> {
  const storage = fakeStorage()
  if (stored !== undefined) storage.setItem(KEY, JSON.stringify(stored))
  vi.stubGlobal('localStorage', storage)
  vi.stubGlobal('location', { origin, protocol: 'https:' })
  let written = ''
  vi.stubGlobal('document', {
    set cookie(value: string) {
      written = value
    },
  })
  return () => {
    const value = /^taiyaku_display=([\w-]+);/.exec(written)?.[1]
    if (value === undefined) throw new Error('no display cookie written')
    expect(value.length).toBeLessThanOrEqual(768)
    return JSON.parse(Buffer.from(value, 'base64url').toString('utf8'))
  }
}

const ids = (from: number, to: number) =>
  Array.from({ length: to - from + 1 }, (_, i) => from + i)

afterEach(() => {
  vi.unstubAllGlobals()
})

it('keeps the collapsed groups per account under sidebar-groups', () => {
  const cookie = browser()
  expect(KEY).toBe('taiyaku.prefs.sidebar-groups')
  setGroupCollapsed(1, 7, true)
  setGroupCollapsed(2, 3, true)
  setGroupCollapsed(1, 9, true)
  expect(JSON.parse(localStorage.getItem(KEY) ?? 'null')).toEqual({
    1: [7, 9],
    2: [3],
  })
  expect([...collapsedGroups(1)]).toEqual([7, 9])
  expect(cookie().collapsedGroups).toEqual({ 1: [7, 9], 2: [3] })
  setGroupCollapsed(1, 7, false)
  setGroupCollapsed(2, 3, false)
  expect(localStorage.getItem(KEY)).toBe('{"1":[9]}')
  expect(cookie().collapsedGroups).toEqual({ 1: [9] })
})

it('reads a store it did not write as nothing collapsed', () => {
  browser({ 1: 'seven', 2: [7, '8', 1.5, null], 3: { 4: [5] } })
  expect([...collapsedGroups(1)]).toEqual([])
  expect([...collapsedGroups(2)]).toEqual([7])
  expect([...collapsedGroups(3)]).toEqual([])
  expect([...collapsedGroups(4)]).toEqual([])
})

it('writes no slice to the cookie with nothing collapsed', () => {
  const cookie = browser()
  syncDocumentPreferences()
  expect(cookie()).not.toHaveProperty('collapsedGroups')
})

it('writes at most 64 collapsed groups in all to the cookie, the store keeping the rest', () => {
  const stored = { 1: ids(1, 40), 2: ids(41, 70) }
  const cookie = browser(stored)
  syncDocumentPreferences()
  expect(cookie().collapsedGroups).toEqual({ 1: ids(1, 40), 2: ids(41, 64) })
  expect(JSON.parse(localStorage.getItem(KEY) ?? 'null')).toEqual(stored)
})

it('leaves out only the collapsed groups that would make the cookie longer than the server reads', () => {
  const stored = { 1: ids(2 ** 53 - 64, 2 ** 53 - 1) }
  const length = (display: object) =>
    Buffer.from(JSON.stringify(display)).toString('base64url').length
  const counts = new Set<number>()
  // Origins one character longer each, over more than one id's length, so
  // the count that fits takes at least two neighbouring values.
  for (let longer = 0; longer <= 24; longer++) {
    const cookie = browser(stored, `https://${'b'.repeat(longer + 1)}.example`)
    syncDocumentPreferences()
    const written = cookie()
    const kept = (written.collapsedGroups as Record<string, number[]>)[1] ?? []
    expect(kept).toEqual(stored[1].slice(0, kept.length))
    expect(written).toMatchObject({ version: 2, theme: 'system' })
    expect(length(written)).toBeLessThanOrEqual(768)
    // One more would not have fitted.
    const more = stored[1].slice(0, kept.length + 1)
    expect(
      length({ ...written, collapsedGroups: { 1: more } }),
    ).toBeGreaterThan(768)
    counts.add(kept.length)
  }
  expect(counts.size).toBeGreaterThan(1)
})
