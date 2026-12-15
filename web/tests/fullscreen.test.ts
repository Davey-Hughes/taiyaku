import { describe, expect, it, vi } from 'vitest'
import {
  canFullscreen,
  exitFullscreen,
  type FullscreenDoc,
  isFullscreen,
  toggleFullscreen,
} from '../src/fullscreen'
import {
  fullscreenModule,
  TOGGLE_INTENT,
  TOGGLE_KEY,
} from '../src/modules/fullscreen'

describe('canFullscreen', () => {
  it('returns true for standard fullscreenEnabled and requestFullscreen', () => {
    const doc: FullscreenDoc = {
      fullscreenEnabled: true,
      documentElement: { requestFullscreen: vi.fn() },
    }
    expect(canFullscreen(doc)).toBe(true)
  })

  it('returns true for Safari webkitFullscreenEnabled and webkitRequestFullscreen', () => {
    const doc: FullscreenDoc = {
      webkitFullscreenEnabled: true,
      documentElement: { webkitRequestFullscreen: vi.fn() },
    }
    expect(canFullscreen(doc)).toBe(true)
  })

  it('returns false when fullscreen is disabled, missing, or called without a document', () => {
    expect(canFullscreen()).toBe(false)
    expect(canFullscreen({})).toBe(false)
    expect(
      canFullscreen({
        fullscreenEnabled: false,
        documentElement: { requestFullscreen: vi.fn() },
      }),
    ).toBe(false)
    expect(
      canFullscreen({
        webkitFullscreenEnabled: false,
        documentElement: { webkitRequestFullscreen: vi.fn() },
      }),
    ).toBe(false)
    expect(canFullscreen({ fullscreenEnabled: true })).toBe(false)
    expect(
      canFullscreen({
        fullscreenEnabled: true,
        documentElement: {},
      }),
    ).toBe(false)
  })
})

describe('isFullscreen', () => {
  it('reads fullscreenElement or falls back to webkitFullscreenElement', () => {
    const el = {}
    expect(isFullscreen()).toBe(false)
    expect(isFullscreen({})).toBe(false)
    expect(
      isFullscreen({ fullscreenElement: null, webkitFullscreenElement: null }),
    ).toBe(false)
    expect(isFullscreen({ fullscreenElement: el })).toBe(true)
    expect(
      isFullscreen({ fullscreenElement: null, webkitFullscreenElement: el }),
    ).toBe(true)
  })
})

describe('toggleFullscreen', () => {
  it('calls documentElement.requestFullscreen when inactive and doc.exitFullscreen when active', () => {
    let requestThis: unknown
    const requestFullscreen = vi.fn(function (this: unknown) {
      requestThis = this
      return Promise.resolve()
    })
    let exitThis: unknown
    const exitFullscreenMock = vi.fn(function (this: unknown) {
      exitThis = this
      return Promise.resolve()
    })
    const documentElement = { requestFullscreen }
    const doc: FullscreenDoc = {
      fullscreenEnabled: true,
      fullscreenElement: null,
      documentElement,
      exitFullscreen: exitFullscreenMock,
    }

    toggleFullscreen(doc)
    expect(requestFullscreen).toHaveBeenCalledTimes(1)
    expect(requestThis).toBe(documentElement)
    expect(exitFullscreenMock).not.toHaveBeenCalled()

    doc.fullscreenElement = documentElement
    toggleFullscreen(doc)
    expect(exitFullscreenMock).toHaveBeenCalledTimes(1)
    expect(exitThis).toBe(doc)
  })

  it('falls back to webkit methods when standard methods are absent', () => {
    const webkitRequestFullscreen = vi.fn()
    const webkitExitFullscreen = vi.fn()
    const doc: FullscreenDoc = {
      webkitFullscreenEnabled: true,
      webkitFullscreenElement: null,
      documentElement: { webkitRequestFullscreen },
      webkitExitFullscreen,
    }

    toggleFullscreen(doc)
    expect(webkitRequestFullscreen).toHaveBeenCalledTimes(1)
    expect(webkitExitFullscreen).not.toHaveBeenCalled()

    doc.webkitFullscreenElement = doc.documentElement
    toggleFullscreen(doc)
    expect(webkitExitFullscreen).toHaveBeenCalledTimes(1)
  })

  it('is a no-op when unsupported or missing a document', () => {
    const requestFullscreen = vi.fn()
    const exitFullscreenMock = vi.fn()
    toggleFullscreen()
    toggleFullscreen({
      fullscreenEnabled: false,
      fullscreenElement: null,
      documentElement: { requestFullscreen },
      exitFullscreen: exitFullscreenMock,
    })
    expect(requestFullscreen).not.toHaveBeenCalled()
    expect(exitFullscreenMock).not.toHaveBeenCalled()
  })

  it('catches rejected fullscreen promises without unhandled rejections', async () => {
    const doc: FullscreenDoc = {
      fullscreenEnabled: true,
      fullscreenElement: null,
      documentElement: {
        requestFullscreen: () => Promise.reject(new Error('not allowed')),
      },
      exitFullscreen: () => Promise.reject(new Error('exit failed')),
    }

    expect(() => toggleFullscreen(doc)).not.toThrow()
    doc.fullscreenElement = doc.documentElement
    expect(() => toggleFullscreen(doc)).not.toThrow()
    await Promise.resolve()
    await Promise.resolve()
  })

  it('catches synchronous throws from fullscreen API calls', () => {
    const doc: FullscreenDoc = {
      fullscreenEnabled: true,
      fullscreenElement: null,
      documentElement: {
        requestFullscreen: () => {
          throw new Error('sync block')
        },
      },
      exitFullscreen: () => {
        throw new Error('sync exit block')
      },
    }

    expect(() => toggleFullscreen(doc)).not.toThrow()
    doc.fullscreenElement = doc.documentElement
    expect(() => toggleFullscreen(doc)).not.toThrow()
  })
})

describe('exitFullscreen', () => {
  it('calls exitFullscreen or webkitExitFullscreen only when active', () => {
    const exitMock = vi.fn(() => Promise.resolve())
    const webkitExitMock = vi.fn()

    exitFullscreen()
    exitFullscreen({ fullscreenElement: null, exitFullscreen: exitMock })
    expect(exitMock).not.toHaveBeenCalled()

    exitFullscreen({ fullscreenElement: {}, exitFullscreen: exitMock })
    expect(exitMock).toHaveBeenCalledTimes(1)

    exitFullscreen({
      webkitFullscreenElement: {},
      webkitExitFullscreen: webkitExitMock,
    })
    expect(webkitExitMock).toHaveBeenCalledTimes(1)
  })

  it('catches rejected exitFullscreen promises without unhandled rejections', async () => {
    expect(() =>
      exitFullscreen({
        fullscreenElement: {},
        exitFullscreen: () => Promise.reject(new Error('denied')),
      }),
    ).not.toThrow()
    await Promise.resolve()
    await Promise.resolve()
  })
})

describe('fullscreenModule', () => {
  it('declares id, empty defaults, and f mapped to fullscreen:toggle', () => {
    expect(TOGGLE_KEY).toBe('f')
    expect(TOGGLE_INTENT).toBe('fullscreen:toggle')
    expect(fullscreenModule.id).toBe('fullscreen')
    expect(fullscreenModule.label).toBe('Fullscreen')
    expect(fullscreenModule.defaults).toEqual({})
    expect(fullscreenModule.keys).toEqual([
      {
        key: 'f',
        intent: 'fullscreen:toggle',
        label: 'enter or leave fullscreen',
      },
    ])
  })
})
