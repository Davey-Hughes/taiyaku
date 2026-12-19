import { describe, expect, it, vi } from 'vitest'
import { assetVersion, copyAssetVersion } from '../src/assetVersion'
import type { At, Resolver } from '../src/resolver'
import { fakeResolver, whole } from './support/fixtures'

/**
 * A resolver whose edition `e` is two members (`aaa` as `.cbz` of ten pages,
 * `bbb` as `.PDF` of five) and edition `m` covers suffix boundary cases:
 * `memberPage` and `memberPath` stand in for the core rather than deriving them.
 */
function twoMembers(): Resolver & {
  memberPage: ReturnType<typeof vi.fn>
  memberPath: ReturnType<typeof vi.fn>
} {
  const memberPage = vi.fn((edition: string, slot: number): At | undefined => {
    if (edition === 'm' && slot < 5) {
      return { sha256: `m${slot}`, nth: 0, page: 0 }
    }
    if (edition !== 'e' || slot >= 15) return undefined
    return slot < 10
      ? { sha256: 'aaa', nth: 0, page: slot }
      : { sha256: 'bbb', nth: 0, page: slot - 10 }
  })
  const mixedPaths = ['ch01.cbz', 'ch02.pdf', 'ch03.PDF', 'doc.pdf.cbz', 'pdf']
  const memberPath = vi.fn(
    (edition: string, slot: number): string | undefined => {
      if (edition === 'm') return mixedPaths[slot]
      if (edition !== 'e' || slot >= 15) return undefined
      return slot < 10 ? 'ch01.cbz' : 'ch02.PDF'
    },
  )
  return {
    ...fakeResolver({ e: whole(15), m: whole(5) }, {}),
    memberPage,
    memberPath,
  }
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
    expect(resolver.memberPath).not.toHaveBeenCalled()
  })

  it('builds none for a slot the resolver names no page for', () => {
    expect(assetVersion(twoMembers(), 'e', 15, '2-j1')).toBeUndefined()
    expect(assetVersion(twoMembers(), 'x', 0, '2-j1')).toBeUndefined()
  })

  it('appends a render tag only on ASCII case-insensitive extension suffix matches', () => {
    const resolver = twoMembers()
    const tags = { '.pdf': 'xdeadbeef' }
    expect(assetVersion(resolver, 'e', 3, '1-j1', tags)).toBe('aaa-3-1-j1')
    expect(assetVersion(resolver, 'e', 12, '2-j1', tags)).toBe(
      'bbb-2-2-j1-xdeadbeef',
    )
    expect(assetVersion(resolver, 'm', 0, '2-j1', tags)).toBe('m0-0-2-j1')
    expect(assetVersion(resolver, 'm', 1, '2-j1', tags)).toBe(
      'm1-0-2-j1-xdeadbeef',
    )
    expect(assetVersion(resolver, 'm', 2, '2-j1', tags)).toBe(
      'm2-0-2-j1-xdeadbeef',
    )
    expect(assetVersion(resolver, 'm', 3, '2-j1', tags)).toBe('m3-0-2-j1')
    expect(assetVersion(resolver, 'm', 4, '2-j1', tags)).toBe('m4-0-2-j1')

    // Unicode Kelvin sign must not fold to ASCII 'k'.
    const kelvin: Resolver = {
      ...twoMembers(),
      memberPath: () => 'book.\u212A',
    }
    expect(assetVersion(kelvin, 'e', 12, '2-j1', { '.k': 'x11111111' })).toBe(
      'bbb-2-2-j1',
    )
  })

  it('omits the render tag when tags are absent, empty, unmatched, or memberPath is omitted', () => {
    const resolver = twoMembers()
    expect(assetVersion(resolver, 'e', 12, '2-j1', undefined)).toBe(
      'bbb-2-2-j1',
    )
    expect(assetVersion(resolver, 'e', 12, '2-j1', {})).toBe('bbb-2-2-j1')
    expect(
      assetVersion(resolver, 'e', 12, '2-j1', { '.epub': 'x11111111' }),
    ).toBe('bbb-2-2-j1')
    expect(assetVersion(resolver, 'e', 12, '2-j1', { '': 'x11111111' })).toBe(
      'bbb-2-2-j1',
    )
    expect(assetVersion(resolver, 'e', 12, '2-j1', { '.pdf': '' })).toBe(
      'bbb-2-2-j1',
    )
    expect(
      assetVersion(resolver, 'e', 12, '2-j1', {
        '.pdf': undefined as unknown as string,
      }),
    ).toBe('bbb-2-2-j1')

    const { memberPath: _omitted, ...withoutPath } = twoMembers()
    expect(
      assetVersion(withoutPath, 'e', 12, '2-j1', { '.pdf': 'xdeadbeef' }),
    ).toBe('bbb-2-2-j1')

    const undefinedPath: Resolver = {
      ...twoMembers(),
      memberPath: () => undefined,
    }
    expect(
      assetVersion(undefinedPath, 'e', 12, '2-j1', { '.pdf': 'xdeadbeef' }),
    ).toBe('bbb-2-2-j1')
  })

  it('asks the resolver once for each edition and slot, whichever half it is spelt with', () => {
    const resolver = twoMembers()
    expect(
      assetVersion(resolver, 'e', 12, '2-j1', { '.pdf': 'xdeadbeef' }),
    ).toBe('bbb-2-2-j1-xdeadbeef')
    expect(
      assetVersion(resolver, 'e', 12, '2-j1', { '.pdf': 'xdeadbeef' }),
    ).toBe('bbb-2-2-j1-xdeadbeef')
    expect(
      assetVersion(resolver, 'e', 12, '1-j1', { '.pdf': 'xdeadbeef' }),
    ).toBe('bbb-2-1-j1-xdeadbeef')
    // Changing renderTags reuses the cached prefix and path without another lookup.
    expect(
      assetVersion(resolver, 'e', 12, '2-j1', { '.pdf': 'xcafebabe' }),
    ).toBe('bbb-2-2-j1-xcafebabe')
    expect(resolver.memberPage).toHaveBeenCalledTimes(1)
    expect(resolver.memberPath).toHaveBeenCalledTimes(1)
    // A slot with no page is remembered as none too, not asked again.
    assetVersion(resolver, 'e', 15, '2-j1', { '.pdf': 'xdeadbeef' })
    assetVersion(resolver, 'e', 15, '2-j1', { '.pdf': 'xdeadbeef' })
    expect(resolver.memberPage).toHaveBeenCalledTimes(2)
    expect(resolver.memberPath).toHaveBeenCalledTimes(1)
    assetVersion(resolver, 'e', 11, '2-j1', { '.pdf': 'xdeadbeef' })
    assetVersion(resolver, 'x', 12, '2-j1', { '.pdf': 'xdeadbeef' })
    expect(resolver.memberPage).toHaveBeenCalledTimes(4)
    expect(resolver.memberPath).toHaveBeenCalledTimes(2)
  })

  it('asks a resolver that replaced another afresh', () => {
    const first = twoMembers()
    const second = twoMembers()
    second.memberPage.mockImplementation(() => ({
      sha256: 'ccc',
      nth: 0,
      page: 7,
    }))
    second.memberPath.mockImplementation(() => 'replaced.cbz')
    expect(assetVersion(first, 'e', 12, '2-j1', { '.pdf': 'xdeadbeef' })).toBe(
      'bbb-2-2-j1-xdeadbeef',
    )
    expect(assetVersion(second, 'e', 12, '2-j1', { '.pdf': 'xdeadbeef' })).toBe(
      'ccc-7-2-j1',
    )
    expect(second.memberPage).toHaveBeenCalledTimes(1)
    expect(second.memberPath).toHaveBeenCalledTimes(1)
  })
})

describe('copyAssetVersion', () => {
  it('computes copy asset versions with optional ASCII case-insensitive render tags', () => {
    const tags = { '.pdf': 'xdeadbeef', '.epub': 'xcafebabe' }
    expect(copyAssetVersion('aaa', 0, undefined, 'a.pdf', tags)).toBeUndefined()
    expect(copyAssetVersion('aaa', 0, '3-j1', 'v01.cbz', tags)).toBe(
      'aaa-0-3-j1',
    )
    expect(copyAssetVersion('aaa', 0, '3-j1', 'v01.pdf', tags)).toBe(
      'aaa-0-3-j1-xdeadbeef',
    )
    expect(copyAssetVersion('aaa', 4, '4-j1', 'v01.PDF', tags)).toBe(
      'aaa-4-4-j1-xdeadbeef',
    )
    expect(copyAssetVersion('aaa', 0, '3-j1', 'novel.EPUB', tags)).toBe(
      'aaa-0-3-j1-xcafebabe',
    )
    expect(copyAssetVersion('aaa', 0, '3-j1', 'doc.pdf.cbz', tags)).toBe(
      'aaa-0-3-j1',
    )
    expect(copyAssetVersion('aaa', 0, '3-j1')).toBe('aaa-0-3-j1')
    expect(
      copyAssetVersion('aaa', 0, '3-j1', 'book.\u212A', { '.k': 'x11111111' }),
    ).toBe('aaa-0-3-j1')
  })
})
