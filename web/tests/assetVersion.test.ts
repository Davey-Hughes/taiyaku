import { describe, expect, it, vi } from 'vitest'
import { assetVersion } from '../src/assetVersion'
import type { At, Resolver } from '../src/resolver'
import { fakeResolver, whole } from './support/fixtures'

/**
 * A resolver whose edition `e` is two members, `aaa` of ten pages and
 * `bbb` of five, as the core numbers them: `memberPage` is the core's
 * answer, so this stands in for it rather than working it out.
 */
function twoMembers(): Resolver & { memberPage: ReturnType<typeof vi.fn> } {
  const memberPage = vi.fn((edition: string, slot: number): At | undefined => {
    if (edition !== 'e' || slot >= 15) return undefined
    return slot < 10
      ? { sha256: 'aaa', nth: 0, page: slot }
      : { sha256: 'bbb', nth: 0, page: slot - 10 }
  })
  return { ...fakeResolver({ e: whole(15) }, {}), memberPage }
}

describe('assetVersion', () => {
  it('computes member sha256 and within-member offset across multi-member editions', () => {
    const resolver = twoMembers()
    expect(assetVersion(resolver, 'e', 12, '2-j1')).toBe('bbb-2-2-j1')
    expect(assetVersion(resolver, 'e', 3, '1-j1')).toBe('aaa-3-1-j1')
    expect(resolver.memberPage).toHaveBeenCalledWith('e', 12)
  })

  it('builds none without the server’s half, and asks the resolver nothing', () => {
    const resolver = twoMembers()
    expect(assetVersion(resolver, 'e', 12, undefined)).toBeUndefined()
    expect(resolver.memberPage).not.toHaveBeenCalled()
  })

  it('builds none for a slot the resolver names no page for', () => {
    expect(assetVersion(twoMembers(), 'e', 15, '2-j1')).toBeUndefined()
    expect(assetVersion(twoMembers(), 'x', 0, '2-j1')).toBeUndefined()
  })

  it('asks the resolver once for each edition and slot, whichever half it is spelt with', () => {
    const resolver = twoMembers()
    assetVersion(resolver, 'e', 12, '2-j1')
    assetVersion(resolver, 'e', 12, '2-j1')
    assetVersion(resolver, 'e', 12, '1-j1')
    expect(resolver.memberPage).toHaveBeenCalledTimes(1)
    // A slot with no page is remembered as none too, not asked again.
    assetVersion(resolver, 'e', 15, '2-j1')
    assetVersion(resolver, 'e', 15, '2-j1')
    expect(resolver.memberPage).toHaveBeenCalledTimes(2)
    assetVersion(resolver, 'e', 11, '2-j1')
    assetVersion(resolver, 'x', 12, '2-j1')
    expect(resolver.memberPage).toHaveBeenCalledTimes(4)
  })

  it('asks a resolver that replaced another afresh', () => {
    const first = twoMembers()
    const second = twoMembers()
    second.memberPage.mockImplementation(() => ({
      sha256: 'ccc',
      nth: 0,
      page: 7,
    }))
    expect(assetVersion(first, 'e', 12, '2-j1')).toBe('bbb-2-2-j1')
    expect(assetVersion(second, 'e', 12, '2-j1')).toBe('ccc-7-2-j1')
  })
})
