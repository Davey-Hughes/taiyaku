import { describe, expect, it } from 'vitest'
import type { LibraryStatus } from '../src/library'
import {
  floatingSearchTop,
  hasBlockingModal,
  isEscapeBlur,
  isHeadAtDock,
  isHeadPinnedAtTop,
  isRectInView,
  isSearchBoxVisible,
  isSearchHotkey,
  librarySearchUrl,
  type Rect,
  searchScopeOf,
} from '../src/searchHotkey'
import { topLevel } from './support/arrangement'

function keyEvent(
  over: Partial<
    Pick<
      KeyboardEvent,
      | 'key'
      | 'ctrlKey'
      | 'metaKey'
      | 'altKey'
      | 'isComposing'
      | 'defaultPrevented'
      | 'target'
    > & { keyCode?: number }
  > = {},
) {
  return {
    key: '/',
    ctrlKey: false,
    metaKey: false,
    altKey: false,
    isComposing: false,
    defaultPrevented: false,
    target: { tagName: 'BODY' } as unknown as EventTarget,
    ...over,
  }
}

const elWithRect = (rect: Rect) => ({
  getBoundingClientRect: () => rect as DOMRect,
})

const STATUS: LibraryStatus = {
  libraries: [
    { id: 1, name: 'Manga', scanned: true },
    { id: 2, name: 'Books', scanned: true },
  ],
  // Group 8 is empty, and library 9, group 9's only one, is not listed.
  arrangement: [
    { kind: 'group', id: 7, name: 'Shelves', libraries: [2] },
    { kind: 'group', id: 8, name: 'Empty', libraries: [] },
    { kind: 'group', id: 9, name: 'Hidden', libraries: [9] },
    ...topLevel(1),
  ],
  restricted: false,
}

describe('isSearchHotkey', () => {
  it('accepts unmodified / on non-text targets when no modal is open', () => {
    expect(isSearchHotkey(keyEvent(), false)).toBe(true)
    expect(
      isSearchHotkey(
        keyEvent({ target: { tagName: 'BUTTON' } as unknown as EventTarget }),
        false,
      ),
    ).toBe(true)
    expect(
      isSearchHotkey(
        keyEvent({ target: { tagName: 'A' } as unknown as EventTarget }),
        false,
      ),
    ).toBe(true)
    expect(
      isSearchHotkey(
        keyEvent({
          target: {
            tagName: 'INPUT',
            type: 'checkbox',
          } as unknown as EventTarget,
        }),
        false,
      ),
    ).toBe(true)
    expect(
      isSearchHotkey(
        keyEvent({
          target: {
            tagName: 'INPUT',
            type: 'button',
          } as unknown as EventTarget,
        }),
        false,
      ),
    ).toBe(true)
  })

  it('rejects other keys, modifiers, IME composition, prevented events, and open modals', () => {
    expect(isSearchHotkey(keyEvent({ key: '?' }), false)).toBe(false)
    expect(isSearchHotkey(keyEvent({ key: 'k' }), false)).toBe(false)
    expect(isSearchHotkey(keyEvent({ ctrlKey: true }), false)).toBe(false)
    expect(isSearchHotkey(keyEvent({ metaKey: true }), false)).toBe(false)
    expect(isSearchHotkey(keyEvent({ altKey: true }), false)).toBe(false)
    expect(isSearchHotkey(keyEvent({ isComposing: true }), false)).toBe(false)
    expect(isSearchHotkey(keyEvent({ keyCode: 229 }), false)).toBe(false)
    expect(isSearchHotkey(keyEvent({ defaultPrevented: true }), false)).toBe(
      false,
    )
    expect(isSearchHotkey(keyEvent(), true)).toBe(false)
  })

  it('rejects text-entry targets', () => {
    for (const target of [
      { tagName: 'INPUT', type: 'text' },
      { tagName: 'INPUT', type: 'search' },
      { tagName: 'TEXTAREA' },
      { tagName: 'SELECT' },
      { tagName: 'DIV', isContentEditable: true },
    ]) {
      expect(
        isSearchHotkey(
          keyEvent({ target: target as unknown as EventTarget }),
          false,
        ),
      ).toBe(false)
    }
  })
})

describe('isEscapeBlur', () => {
  it('accepts non-composing Escape and rejects IME or other keys', () => {
    expect(isEscapeBlur({ key: 'Escape', isComposing: false })).toBe(true)
    expect(
      isEscapeBlur({ key: 'Escape', isComposing: false, keyCode: 27 }),
    ).toBe(true)
    expect(isEscapeBlur({ key: 'Escape', isComposing: true })).toBe(false)
    expect(
      isEscapeBlur({ key: 'Escape', isComposing: false, keyCode: 229 }),
    ).toBe(false)
    expect(isEscapeBlur({ key: 'Enter', isComposing: false })).toBe(false)
  })
})

describe('hasBlockingModal', () => {
  it('queries for aria-modal, open dialog, and alertdialog selectors', () => {
    const seen: string[] = []
    const rootWithMatch = {
      querySelector: (selector: string) => {
        seen.push(selector)
        return {} as Element
      },
    } as unknown as ParentNode
    const rootEmpty = {
      querySelector: () => null,
    } as unknown as ParentNode

    expect(hasBlockingModal(rootWithMatch)).toBe(true)
    expect(seen[0]).toContain('[aria-modal="true"]')
    expect(seen[0]).toContain('dialog[open]')
    expect(seen[0]).toContain('[role="alertdialog"]')
    expect(hasBlockingModal(rootEmpty)).toBe(false)
  })
})

describe('isRectInView and isSearchBoxVisible', () => {
  it('rejects zero-size rects and accepts 1px subpixel rounding', () => {
    const bounds = { top: 0, bottom: 800 }
    expect(
      isRectInView({ top: 10, bottom: 10, width: 200, height: 0 }, bounds),
    ).toBe(false)
    expect(
      isRectInView({ top: 10, bottom: 46, width: 0, height: 36 }, bounds),
    ).toBe(false)
    expect(
      isRectInView({ top: -0.5, bottom: 35.5, width: 200, height: 36 }, bounds),
    ).toBe(true)
    expect(
      isRectInView(
        { top: 764.5, bottom: 800.5, width: 200, height: 36 },
        bounds,
      ),
    ).toBe(true)
    expect(
      isRectInView(
        { top: 10, bottom: 46, width: 200, height: 36 },
        { top: 50, bottom: 50 },
      ),
    ).toBe(false)
  })

  it('checks box against <main> bounds on desktop', () => {
    const main = elWithRect({ top: 0, bottom: 800, width: 1000, height: 800 })
    expect(
      isSearchBoxVisible(
        elWithRect({ top: 16, bottom: 52, width: 320, height: 36 }),
        main,
        null,
        800,
      ),
    ).toBe(true)
    expect(
      isSearchBoxVisible(
        elWithRect({ top: -10, bottom: 26, width: 320, height: 36 }),
        main,
        null,
        800,
      ),
    ).toBe(false)
    expect(
      isSearchBoxVisible(
        elWithRect({ top: 790, bottom: 826, width: 320, height: 36 }),
        main,
        null,
        800,
      ),
    ).toBe(false)
  })

  it('checks box below the sticky phone bar line on phone layout', () => {
    const main = elWithRect({ top: 0, bottom: 1200, width: 390, height: 1200 })
    expect(
      isSearchBoxVisible(
        elWithRect({ top: 64, bottom: 100, width: 350, height: 36 }),
        main,
        56,
        844,
      ),
    ).toBe(true)
    expect(
      isSearchBoxVisible(
        elWithRect({ top: 20, bottom: 56, width: 350, height: 36 }),
        main,
        56,
        844,
      ),
    ).toBe(false)
    expect(
      isSearchBoxVisible(
        elWithRect({ top: 40, bottom: 76, width: 350, height: 36 }),
        main,
        56,
        844,
      ),
    ).toBe(false)
  })

  it('falls back to viewport bounds when both main and topLine are null', () => {
    expect(
      isSearchBoxVisible(
        elWithRect({ top: 10, bottom: 46, width: 300, height: 36 }),
        null,
        null,
        800,
      ),
    ).toBe(true)
    expect(
      isSearchBoxVisible(
        elWithRect({ top: -20, bottom: 16, width: 300, height: 36 }),
        null,
        null,
        800,
      ),
    ).toBe(false)
  })
})

describe('floatingSearchTop and isHeadAtDock', () => {
  it('returns undefined on desktop and aligns one 16px page padding below the phone bar', () => {
    expect(floatingSearchTop(null)).toBeUndefined()
    expect(floatingSearchTop(0)).toBe(16)
    expect(floatingSearchTop(52)).toBe(68)
    expect(floatingSearchTop(52.4)).toBe(69)
  })

  it('docks only once .page-head reaches the floating bar resting top on desktop and phone', () => {
    const main = elWithRect({ top: 0, bottom: 800, width: 1000, height: 800 })
    // Desktop: floating bar rests at top=16px, so head at top=8px is NOT docked yet.
    expect(
      isHeadAtDock(
        elWithRect({ top: 8, bottom: 48, width: 800, height: 40 }),
        main,
        null,
        800,
      ),
    ).toBe(false)
    expect(
      isHeadAtDock(
        elWithRect({ top: 16, bottom: 56, width: 800, height: 40 }),
        main,
        null,
        800,
      ),
    ).toBe(true)

    // Phone: phone bar at 52px → dock top at 68px.
    expect(
      isHeadAtDock(
        elWithRect({ top: 60, bottom: 100, width: 350, height: 40 }),
        main,
        52,
        844,
      ),
    ).toBe(false)
    expect(
      isHeadAtDock(
        elWithRect({ top: 68, bottom: 108, width: 350, height: 40 }),
        main,
        52,
        844,
      ),
    ).toBe(true)
  })

  it('pins at top only on desktop when scrollTop is 0 and .page-head sits at the dock line', () => {
    const atTop = {
      scrollTop: 0,
      getBoundingClientRect: () =>
        ({
          top: 0,
          bottom: 800,
          width: 1000,
          height: 800,
        }) as DOMRect,
    }
    const scrolled = { ...atTop, scrollTop: 12 }
    const headAtDock = elWithRect({
      top: 16,
      bottom: 56,
      width: 800,
      height: 40,
    })
    const headBelowAlert = elWithRect({
      top: 56,
      bottom: 96,
      width: 800,
      height: 40,
    })

    expect(isHeadPinnedAtTop(headAtDock, atTop, null)).toBe(true)
    expect(isHeadPinnedAtTop(headAtDock, scrolled, null)).toBe(false)
    expect(isHeadPinnedAtTop(headAtDock, atTop, 45)).toBe(false)
    expect(isHeadPinnedAtTop(headAtDock, null, null)).toBe(false)
    expect(isHeadPinnedAtTop(headBelowAlert, atTop, null)).toBe(false)
    expect(
      isHeadPinnedAtTop(
        elWithRect({ top: 16, bottom: 16, width: 0, height: 0 }),
        atTop,
        null,
      ),
    ).toBe(false)
    expect(
      isHeadPinnedAtTop(
        elWithRect({ top: 20, bottom: 60, width: 800, height: 40 }),
        atTop,
        null,
        20,
      ),
    ).toBe(true)
  })
})

describe('searchScopeOf', () => {
  it('is unoffered when status is missing, empty, invalid, or unknown', () => {
    expect(searchScopeOf('', undefined).offered).toBe(false)
    expect(
      searchScopeOf('', { libraries: [], arrangement: [], restricted: false })
        .offered,
    ).toBe(false)
    expect(searchScopeOf('?library=999', STATUS).offered).toBe(false)
    expect(searchScopeOf('?library=abc', STATUS).offered).toBe(false)
  })

  it.each([
    ['is not listed', '?group=999'],
    ['is no id', '?group=abc'],
    ['is empty', '?group=8'],
    ['holds no library the account sees', '?group=9'],
    ['comes with a library', '?group=7&library=2'],
  ])('is unoffered for a group that %s', (_why, search) => {
    expect(searchScopeOf(search, STATUS)).toEqual({
      offered: false,
      narrow: undefined,
      placeholder: 'Search every library',
    })
  })

  it('scopes to the named group', () => {
    expect(searchScopeOf('?group=7&q=yotsuba', STATUS)).toEqual({
      offered: true,
      narrow: { group: 7 },
      placeholder: 'Search Shelves',
    })
  })

  it('scopes to every library or the named library when valid', () => {
    expect(searchScopeOf('', STATUS)).toEqual({
      offered: true,
      narrow: undefined,
      placeholder: 'Search every library',
    })
    expect(searchScopeOf('?library=1&q=yotsuba', STATUS)).toEqual({
      offered: true,
      narrow: { library: 1 },
      placeholder: 'Search Manga',
    })
    expect(searchScopeOf('?library=2', STATUS)).toEqual({
      offered: true,
      narrow: { library: 2 },
      placeholder: 'Search Books',
    })
  })
})

describe('librarySearchUrl', () => {
  it('builds /?q= preserving library scope when present', () => {
    expect(librarySearchUrl('foo bar', undefined)).toBe('/?q=foo+bar')
    expect(librarySearchUrl('foo', { library: 2 })).toBe('/?library=2&q=foo')
    expect(librarySearchUrl('', { library: 2 })).toBe('/?library=2')
    expect(librarySearchUrl('', undefined)).toBe('/')
  })

  it('preserves a group scope when present', () => {
    expect(librarySearchUrl('a&b c', { group: 7 })).toBe('/?group=7&q=a%26b+c')
    expect(librarySearchUrl('', { group: 7 })).toBe('/?group=7')
  })
})
