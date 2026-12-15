import { act } from 'react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { type FullscreenState, useFullscreen } from '../src/fullscreen'
import { deferred } from './support/async'
import { mount, unmount } from './support/mount'

const restores: (() => void)[] = []

function defineProp(target: object, key: string, value: unknown): void {
  const hadOwn = Object.hasOwn(target, key)
  const prev = Object.getOwnPropertyDescriptor(target, key)
  Object.defineProperty(target, key, {
    value,
    configurable: true,
    writable: true,
  })
  restores.push(() => {
    if (hadOwn && prev) Object.defineProperty(target, key, prev)
    else Reflect.deleteProperty(target, key)
  })
}

afterEach(() => {
  for (const restore of restores.splice(0).reverse()) restore()
})

function probe() {
  let latest: FullscreenState | undefined
  function Probe() {
    latest = useFullscreen()
    return null
  }
  const host = mount(<Probe />)
  return {
    state: () => {
      if (!latest) throw new Error('not drawn')
      return latest
    },
    unmount: () => unmount(host),
  }
}

describe('useFullscreen', () => {
  it('reports unsupported and inactive when fullscreenEnabled is falsy', () => {
    defineProp(document, 'fullscreenEnabled', false)
    defineProp(document, 'fullscreenElement', null)
    const p = probe()
    expect(p.state().supported).toBe(false)
    expect(p.state().active).toBe(false)
  })

  it('tracks fullscreenchange updates from inactive to active and back', () => {
    const requestFullscreen = vi.fn(() => Promise.resolve())
    const exitFullscreen = vi.fn(() => Promise.resolve())
    defineProp(document, 'fullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', null)
    defineProp(document, 'exitFullscreen', exitFullscreen)
    defineProp(document.documentElement, 'requestFullscreen', requestFullscreen)

    const p = probe()
    expect(p.state().supported).toBe(true)
    expect(p.state().active).toBe(false)

    act(() => {
      defineProp(document, 'fullscreenElement', document.documentElement)
      document.dispatchEvent(new Event('fullscreenchange'))
    })
    expect(p.state().active).toBe(true)

    act(() => {
      defineProp(document, 'fullscreenElement', null)
      document.dispatchEvent(new Event('fullscreenchange'))
    })
    expect(p.state().active).toBe(false)
  })

  it('tracks webkitfullscreenchange updates with prefixed Safari properties', () => {
    const webkitRequestFullscreen = vi.fn()
    const webkitExitFullscreen = vi.fn()
    defineProp(document, 'fullscreenEnabled', undefined)
    defineProp(document, 'webkitFullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', undefined)
    defineProp(document, 'webkitFullscreenElement', null)
    defineProp(document, 'webkitExitFullscreen', webkitExitFullscreen)
    defineProp(
      document.documentElement,
      'webkitRequestFullscreen',
      webkitRequestFullscreen,
    )

    const p = probe()
    expect(p.state().supported).toBe(true)
    expect(p.state().active).toBe(false)

    act(() => {
      defineProp(document, 'webkitFullscreenElement', document.documentElement)
      document.dispatchEvent(new Event('webkitfullscreenchange'))
    })
    expect(p.state().active).toBe(true)

    act(() => {
      defineProp(document, 'webkitFullscreenElement', null)
      document.dispatchEvent(new Event('webkitfullscreenchange'))
    })
    expect(p.state().active).toBe(false)
  })

  it('calls toggle to enter fullscreen when inactive and exit when active', () => {
    const requestFullscreen = vi.fn(() => Promise.resolve())
    const exitFullscreen = vi.fn(() => Promise.resolve())
    defineProp(document, 'fullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', null)
    defineProp(document, 'exitFullscreen', exitFullscreen)
    defineProp(document.documentElement, 'requestFullscreen', requestFullscreen)

    const p = probe()
    p.state().toggle()
    expect(requestFullscreen).toHaveBeenCalledTimes(1)
    expect(exitFullscreen).not.toHaveBeenCalled()

    act(() => {
      defineProp(document, 'fullscreenElement', document.documentElement)
      document.dispatchEvent(new Event('fullscreenchange'))
    })
    p.state().toggle()
    expect(exitFullscreen).toHaveBeenCalledTimes(1)
  })

  it('exits fullscreen on unmount only when currently fullscreen', () => {
    const exitFullscreen = vi.fn(() => Promise.resolve())
    defineProp(document, 'fullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', null)
    defineProp(document, 'exitFullscreen', exitFullscreen)
    defineProp(document.documentElement, 'requestFullscreen', vi.fn())

    const inactive = probe()
    inactive.unmount()
    expect(exitFullscreen).not.toHaveBeenCalled()

    const active = probe()
    act(() => {
      defineProp(document, 'fullscreenElement', document.documentElement)
      document.dispatchEvent(new Event('fullscreenchange'))
    })
    active.unmount()
    expect(exitFullscreen).toHaveBeenCalledTimes(1)
  })

  it('removes fullscreenchange listeners on unmount', () => {
    const removed: string[] = []
    const real = document.removeEventListener.bind(document)
    const spy = vi
      .spyOn(document, 'removeEventListener')
      .mockImplementation((type, listener, options) => {
        removed.push(type)
        real(type, listener, options)
      })
    try {
      const p = probe()
      p.unmount()
      expect(removed).toContain('fullscreenchange')
      expect(removed).toContain('webkitfullscreenchange')
    } finally {
      spy.mockRestore()
    }
  })

  it.each(['requested', 'another'] as const)(
    'after unmount, exits only the requested element when %s enters before the request settles',
    async (which) => {
      const entry = deferred<void>()
      const exit = vi.fn(() => {
        defineProp(document, 'fullscreenElement', null)
        return Promise.resolve()
      })
      defineProp(document, 'fullscreenEnabled', true)
      defineProp(document, 'fullscreenElement', null)
      defineProp(document, 'exitFullscreen', exit)
      defineProp(
        document.documentElement,
        'requestFullscreen',
        () => entry.promise,
      )

      const reader = probe()
      reader.state().toggle()
      reader.unmount()
      expect(exit).not.toHaveBeenCalled()

      const element =
        which === 'requested' ? document.documentElement : document.body
      defineProp(document, 'fullscreenElement', element)
      entry.resolve()
      await entry.promise

      expect(document.fullscreenElement).toBe(
        which === 'requested' ? null : element,
      )
    },
  )

  it('exits a void WebKit request that enters after unmount', () => {
    defineProp(document, 'webkitFullscreenEnabled', true)
    defineProp(document, 'webkitFullscreenElement', null)
    defineProp(document, 'webkitExitFullscreen', () => {
      defineProp(document, 'webkitFullscreenElement', null)
    })
    defineProp(document.documentElement, 'webkitRequestFullscreen', () => {})
    const reader = probe()
    reader.state().toggle()
    reader.unmount()
    defineProp(document, 'webkitFullscreenElement', document.documentElement)
    document.documentElement.dispatchEvent(
      new Event('webkitfullscreenchange', { bubbles: true }),
    )
    expect(Reflect.get(document, 'webkitFullscreenElement')).toBeNull()
  })

  it('leaves a newer reader’s fullscreen session active when an old request settles', async () => {
    const oldEntry = deferred<void>()
    const target = document.documentElement
    defineProp(document, 'fullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', null)
    defineProp(document, 'exitFullscreen', () => {
      defineProp(document, 'fullscreenElement', null)
    })
    defineProp(
      target,
      'requestFullscreen',
      vi
        .fn()
        .mockReturnValueOnce(oldEntry.promise)
        .mockImplementationOnce(() => {
          defineProp(document, 'fullscreenElement', target)
          document.dispatchEvent(new Event('fullscreenchange'))
          return Promise.resolve()
        }),
    )
    const previous = probe()
    previous.state().toggle()
    previous.unmount()
    const current = probe()
    act(() => current.state().toggle())
    oldEntry.resolve()
    await oldEntry.promise

    expect(document.fullscreenElement).toBe(target)
    current.unmount()
  })

  it('cleans up an older entry even if a newer reader’s request was refused', async () => {
    const oldEntry = deferred<void>()
    const target = document.documentElement
    defineProp(document, 'fullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', null)
    defineProp(document, 'exitFullscreen', () => {
      defineProp(document, 'fullscreenElement', null)
    })
    defineProp(
      target,
      'requestFullscreen',
      vi
        .fn()
        .mockReturnValueOnce(oldEntry.promise)
        .mockRejectedValueOnce(new Error('refused')),
    )
    const previous = probe()
    previous.state().toggle()
    previous.unmount()
    const current = probe()
    current.state().toggle()
    await Promise.resolve()

    defineProp(document, 'fullscreenElement', target)
    oldEntry.resolve()
    await oldEntry.promise
    expect(document.fullscreenElement).toBeNull()
  })

  it('exits an older late entry after the newer reader has already left fullscreen', async () => {
    const oldEntry = deferred<void>()
    const target = document.documentElement
    function showFullscreen(element: Element | null) {
      defineProp(document, 'fullscreenElement', element)
      document.dispatchEvent(new Event('fullscreenchange'))
    }
    defineProp(document, 'fullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', null)
    defineProp(document, 'exitFullscreen', () => showFullscreen(null))
    defineProp(
      target,
      'requestFullscreen',
      vi
        .fn()
        .mockReturnValueOnce(oldEntry.promise)
        .mockImplementationOnce(() => {
          showFullscreen(target)
          return Promise.resolve()
        }),
    )

    const previous = probe()
    previous.state().toggle()
    previous.unmount()
    const current = probe()
    await act(async () => current.state().toggle())
    expect(document.fullscreenElement).toBe(target)
    act(() => current.state().toggle())
    expect(document.fullscreenElement).toBeNull()

    await act(async () => {
      showFullscreen(target)
      oldEntry.resolve()
    })
    expect(document.fullscreenElement).toBeNull()
  })

  it('does not make a second fullscreen request while the first is pending', async () => {
    const entry = deferred<void>()
    const request = vi.fn(() => entry.promise)
    defineProp(document, 'fullscreenEnabled', true)
    defineProp(document, 'fullscreenElement', null)
    defineProp(document.documentElement, 'requestFullscreen', request)
    const reader = probe()
    reader.state().toggle()
    reader.state().toggle()
    expect(request).toHaveBeenCalledOnce()
    entry.reject(new Error('refused'))
    await Promise.resolve()
    reader.state().toggle()
    expect(request).toHaveBeenCalledTimes(2)
  })

  it('forgets a void WebKit request after an error, leaving later fullscreen alone', () => {
    const target = document.documentElement
    defineProp(document, 'webkitFullscreenEnabled', true)
    defineProp(document, 'webkitFullscreenElement', null)
    defineProp(document, 'webkitExitFullscreen', () => {
      defineProp(document, 'webkitFullscreenElement', null)
    })
    defineProp(target, 'webkitRequestFullscreen', () => {})
    const reader = probe()
    reader.state().toggle()
    reader.unmount()

    target.dispatchEvent(new Event('webkitfullscreenerror', { bubbles: true }))
    defineProp(document, 'webkitFullscreenElement', target)
    target.dispatchEvent(new Event('webkitfullscreenchange', { bubbles: true }))
    expect(Reflect.get(document, 'webkitFullscreenElement')).toBe(target)
  })

  it('keeps a departed reader’s void WebKit request pending across another reader’s toggle', () => {
    const target = document.documentElement
    function showFullscreen(element: Element | null) {
      defineProp(document, 'webkitFullscreenElement', element)
      target.dispatchEvent(
        new Event('webkitfullscreenchange', { bubbles: true }),
      )
    }
    const request = vi
      .fn()
      .mockImplementationOnce(() => {})
      .mockImplementationOnce(() => {
        throw new Error('refused')
      })
    defineProp(document, 'webkitFullscreenEnabled', true)
    defineProp(document, 'webkitFullscreenElement', null)
    defineProp(document, 'webkitExitFullscreen', () => showFullscreen(null))
    defineProp(target, 'webkitRequestFullscreen', request)
    const previous = probe()
    previous.state().toggle()
    previous.unmount()
    const current = probe()
    current.state().toggle()

    act(() => showFullscreen(target))
    expect(Reflect.get(document, 'webkitFullscreenElement')).toBeNull()
    expect(request).toHaveBeenCalledOnce()

    current.state().toggle()
    current.state().toggle()
    expect(request).toHaveBeenCalledTimes(3)
    target.dispatchEvent(new Event('webkitfullscreenerror', { bubbles: true }))
  })
})
