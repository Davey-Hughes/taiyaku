import { act, useLayoutEffect } from 'react'
import { describe, expect, it, onTestFinished, vi } from 'vitest'
import { createCohort, noCohort } from '../src/cohort'
import { unboundedDecodeQueue } from '../src/decode'
import { GroupView, type GroupViewProps } from '../src/GroupView'
import { fitModule } from '../src/modules/fit'
import type { Group } from '../src/pairing'
import { mount, rerender } from './support/mount'

/**
 * `GroupView` in `jsdom`, and the first test in it is the detector for an
 * invariant that `PageView.browser.test.tsx` cannot see.
 *
 * That file imports neither `App` nor this component: it mounts a
 * hand-written replica built from bare `PageView`s, so its tests pass
 * identically whether the group's two-cell shape is right, wrong, or absent.
 * What needs guarding is **node identity across a wide → paired change**, and
 * asking about that needs no layout engine, no real decode and no
 * `getBoundingClientRect`. So it runs here, which means it runs in CI.
 *
 * Every test below is unbuffered, which is what lets them assert on the drawn
 * `<img>` with no decode to arrange: `PageView` puts `src` straight on the
 * element in that mode and reports it through `onShown` all the same. The
 * decode gate itself is `PageView.test.tsx`'s subject, not this file's.
 */

const paired: Group = { slots: [0, 1] }
/** A joined spread: `cellsFor` marks it `wide`; the second cell collapses. */
const spread: Group = { slots: [2, 3], spread: true }
/** An unpartnered page — `alone` without `wide`, which keeps its own half-width cell. */
const solo: Group = { slots: [7] }

function props(over: Partial<GroupViewProps> = {}): GroupViewProps {
  return {
    group: paired,
    mode: 'two',
    reading: 'rtl',
    // A joined spread's halves are one page, and so one address.
    src: (slot) => `/p/${slot === 3 ? 2 : slot}.png`,
    alt: (slot) => `page ${slot}`,
    hug: () => 'centre',
    buffered: false,
    // Neither is reached while unbuffered — `PageView` starts no decode there
    // — but both are required props and a real one says so honestly.
    decodeQueue: unboundedDecodeQueue,
    cohort: noCohort,
    fit: fitModule.defaults,
    onShown: () => undefined,
    ...over,
  }
}

const imagesIn = (host: HTMLElement) => [...host.querySelectorAll('img')]
/** The two-cell layout's first (left) and second (right) cells. */
const firstCell = (host: HTMLElement) =>
  host.firstElementChild?.children[0] as HTMLElement
const secondCell = (host: HTMLElement) =>
  host.firstElementChild?.children[1] as HTMLElement

describe('GroupView, reconciliation', () => {
  // **The detector.** A remount destroys node identity and a prop update
  // preserves it, so this asserts on the element objects themselves rather
  // than on a selector that would match an equivalent-looking replacement.
  //
  // Were the two-page branch to return a bare `<PageView>` for a wide group,
  // both assertions on the wide → paired step would fail: React would see a
  // different element type at that position and mount a fresh subtree with
  // nothing decoded in it.
  it('keeps the same two <img> nodes across a wide group and back', () => {
    const host = mount(<GroupView {...props({ group: paired })} />)
    const [firstImg, secondImg] = imagesIn(host)
    expect(firstImg).toBeDefined()
    expect(secondImg).toBeDefined()

    rerender(<GroupView {...props({ group: solo, reading: 'rtl' })} />)
    expect(imagesIn(host)[0]).toBe(firstImg)
    expect(imagesIn(host)[1]).toBe(secondImg)

    rerender(<GroupView {...props({ group: spread })} />)
    expect(imagesIn(host)[0]).toBe(firstImg)
    expect(imagesIn(host)[1]).toBe(secondImg)

    rerender(<GroupView {...props({ group: paired })} />)
    expect(imagesIn(host)[0]).toBe(firstImg)
    expect(imagesIn(host)[1]).toBe(secondImg)
  })

  // The other half of the same claim: the nodes survived *and* the change was
  // real. Without this, a rerender that silently did nothing would satisfy
  // every assertion above.
  it('changes the sources on those same nodes, rather than nothing happening', () => {
    const host = mount(<GroupView {...props({ group: paired })} />)
    const [firstImg] = imagesIn(host)
    expect(firstImg?.getAttribute('src')).toBe('/p/1.png')

    rerender(<GroupView {...props({ group: spread })} />)
    // `cellsFor` keeps a spread's two slots in slot order, `first` then
    // `second`: neither is reordered by reading direction.
    expect(imagesIn(host).map((i) => i.getAttribute('src'))).toEqual([
      '/p/2.png',
      '/p/2.png',
    ])
    expect(imagesIn(host)[0]).toBe(firstImg)
  })

  // `rtl` puts the higher slot on the left. The mirrored second cell of a
  // `wide` group is not reordered, which `cellsFor` states and this pins from
  // the outside.
  it('orders an ordinary pair by reading direction', () => {
    const host = mount(<GroupView {...props({ reading: 'ltr' })} />)
    expect(imagesIn(host).map((i) => i.getAttribute('src'))).toEqual([
      '/p/0.png',
      '/p/1.png',
    ])
  })
})

describe('GroupView, whether the mirrored cell shows', () => {
  // With nothing reported yet there is nothing on screen to read, so the
  // target's own answer stands — which is what a group's first frame is.
  it('follows the target while the cells have reported nothing', () => {
    const pair = mount(<GroupView {...props({ group: paired })} />)
    expect(firstCell(pair).style.visibility).toBe('')
    expect(firstCell(pair).getAttribute('aria-hidden')).toBeNull()
    expect(secondCell(pair).style.visibility).toBe('')
    expect(secondCell(pair).getAttribute('aria-hidden')).toBeNull()

    const oneRtl = mount(
      <GroupView {...props({ group: solo, reading: 'rtl' })} />,
    )
    expect(firstCell(oneRtl).style.visibility).toBe('hidden')
    expect(firstCell(oneRtl).getAttribute('aria-hidden')).toBe('true')
    expect(secondCell(oneRtl).style.visibility).toBe('')
    expect(secondCell(oneRtl).getAttribute('aria-hidden')).toBeNull()

    const oneLtr = mount(
      <GroupView {...props({ group: solo, reading: 'ltr' })} />,
    )
    expect(firstCell(oneLtr).style.visibility).toBe('')
    expect(firstCell(oneLtr).getAttribute('aria-hidden')).toBeNull()
    expect(secondCell(oneLtr).style.visibility).toBe('hidden')
    expect(secondCell(oneLtr).getAttribute('aria-hidden')).toBe('true')
  })

  // Collapsed, not merely hidden: an unpartnered page keeps its width and the
  // other half goes empty.
  it('collapses the second cell for a spread', () => {
    const host = mount(<GroupView {...props({ group: spread })} />)
    expect(secondCell(host).style.width).toBe('0px')
    expect(secondCell(host).style.visibility).toBe('')
  })

  // The seam is padding on the cells, and a `wide` or `alone` group has no
  // seam to open — padding the visible cell then narrows the box its one page
  // centres in and shifts it off centre.
  it('opens the seam only for a real pair', () => {
    const gap = { ...fitModule.defaults, gap: 40 }
    const pair = mount(<GroupView {...props({ fit: gap })} />)
    expect(firstCell(pair).style.paddingRight).toBe('20px')
    expect(secondCell(pair).style.paddingLeft).toBe('20px')

    const oneRtl = mount(
      <GroupView {...props({ group: solo, reading: 'rtl', fit: gap })} />,
    )
    expect(firstCell(oneRtl).style.paddingRight).toBe('')
    expect(secondCell(oneRtl).style.paddingLeft).toBe('')

    const oneLtr = mount(
      <GroupView {...props({ group: solo, reading: 'ltr', fit: gap })} />,
    )
    expect(firstCell(oneLtr).style.paddingRight).toBe('')
    expect(secondCell(oneLtr).style.paddingLeft).toBe('')
  })

  it('marks data-comic-end-cell only on visible cells', () => {
    const endOf = (host: HTMLElement) =>
      imagesIn(host).map((img) => img.hasAttribute('data-comic-end-cell'))

    expect(
      endOf(
        mount(
          <GroupView
            {...props({ group: solo, reading: 'rtl', observeEnd: true })}
          />,
        ),
      ),
    ).toEqual([false, true])
    expect(
      endOf(
        mount(
          <GroupView
            {...props({ group: solo, reading: 'ltr', observeEnd: true })}
          />,
        ),
      ),
    ).toEqual([true, false])
    expect(
      endOf(
        mount(
          <GroupView
            {...props({ group: spread, reading: 'rtl', observeEnd: true })}
          />,
        ),
      ),
    ).toEqual([true, false])
    expect(
      endOf(
        mount(
          <GroupView
            {...props({ group: paired, reading: 'rtl', observeEnd: true })}
          />,
        ),
      ),
    ).toEqual([true, true])
  })
})

describe('GroupView, the other two modes', () => {
  it('draws one page and no cells at all in single mode', () => {
    const host = mount(<GroupView {...props({ mode: 'single' })} />)
    const images = imagesIn(host)
    expect(images).toHaveLength(1)
    expect(images[0]?.getAttribute('src')).toBe('/p/0.png')
    // Unbuffered, which is what `loading="lazy"` rides on.
    expect(images[0]?.getAttribute('loading')).toBe('lazy')
  })

  it('draws the first slot of a spread as one wide page in scroll mode', () => {
    const host = mount(
      <GroupView {...props({ mode: 'scroll', group: spread })} />,
    )
    expect(imagesIn(host).map((i) => i.getAttribute('src'))).toEqual([
      '/p/2.png',
    ])
  })

  it('holds a page’s room in scroll mode alone, wide for a joined spread', () => {
    const shapeOf = (over: Partial<GroupViewProps>) =>
      imagesIn(mount(<GroupView {...props(over)} />))[0].style.aspectRatio
    expect(shapeOf({ mode: 'scroll', group: solo })).toBe('auto 2 / 3')
    expect(shapeOf({ mode: 'scroll', group: spread })).toBe('auto 4 / 3')
    expect(shapeOf({ mode: 'single', group: solo })).toBe('')
    expect(shapeOf({ mode: 'two' })).toBe('')
  })
})

describe('GroupView, what it asks of its caller', () => {
  // The hug is asked by slot rather than written out here, so the page this
  // draws and the geometry that measures it cannot disagree.
  it('threads the caller hug through to each cell', () => {
    const host = mount(
      <GroupView
        {...props({
          hug: (_group, slot) => (slot === 1 ? 'right-edge' : 'left-edge'),
        })}
      />,
    )
    // `rtl`, so slot 1 is the first cell.
    expect(imagesIn(host)[0]?.style.objectPosition).toBe('100% 50%')
    expect(imagesIn(host)[1]?.style.objectPosition).toBe('0% 50%')
  })

  it('reports which cell painted what, so the caller can hold the record', () => {
    const seen: [string, string | undefined][] = []
    mount(
      <GroupView
        {...props({ onShown: (cell, src) => seen.push([cell, src]) })}
      />,
    )
    expect(seen).toEqual([
      ['first', '/p/1.png'],
      ['second', '/p/0.png'],
    ])
  })

  it('reports again when a turn changes what a cell draws', () => {
    const seen: [string, string | undefined][] = []
    const onShown = (cell: 'first' | 'second', src: string | undefined) =>
      seen.push([cell, src])
    mount(<GroupView {...props({ onShown })} />)
    seen.length = 0
    rerender(<GroupView {...props({ group: spread, onShown })} />)
    expect(seen).toEqual([
      ['first', '/p/2.png'],
      ['second', '/p/2.png'],
    ])
  })
})

describe('GroupView, as it is first drawn', () => {
  /** `group` mounted buffered, with decodes that never settle: each cell's source. */
  const sourcesOf = (group: Group) => {
    vi.stubGlobal(
      'Image',
      class {
        src = ''
        decode = () => new Promise<void>(() => {})
      },
    )
    onTestFinished(() => {
      vi.unstubAllGlobals()
    })
    const host = mount(<GroupView {...props({ group, buffered: true })} />)
    return imagesIn(host).map((img) => img.getAttribute('src'))
  }

  it('holds both halves of a pair until they have decoded', () => {
    expect(sourcesOf(paired)).toEqual([null, null])
  })

  // One page to draw has no partner to wait for, so it paints as it arrives.
  it('holds neither a joined spread nor a page with no partner', () => {
    expect(sourcesOf(spread)).toEqual(['/p/2.png', '/p/2.png'])
    expect(sourcesOf({ slots: [4] })).toEqual(['/p/4.png', '/p/4.png'])
  })
})

describe('GroupView, laid out by what it draws', () => {
  const gap = { ...fitModule.defaults, gap: 40 }

  /** A buffered group in the document, its decodes held until `decode` names their page. */
  function turning(group: Group, opened: 'ltr' | 'rtl') {
    let reading = opened
    const waiting: { src: string; done: () => void }[] = []
    vi.stubGlobal(
      'Image',
      class {
        src = ''
        decode() {
          return new Promise<void>((done) => {
            waiting.push({ src: this.src, done })
          })
        }
      },
    )
    onTestFinished(() => {
      vi.unstubAllGlobals()
    })
    const cohort = createCohort()
    const view = (to: Group) => (
      <GroupView
        {...props({
          group: to,
          reading,
          buffered: true,
          cohort,
          fit: gap,
          hug: (of, slot) =>
            of.slots.length < 2 || of.spread
              ? 'centre'
              : (slot === of.slots[0]) === (reading === 'ltr')
                ? 'right-edge'
                : 'left-edge',
        })}
      />
    )
    const flush = () =>
      act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 0))
      })
    const host = mount(view(group))
    return {
      /** Each cell's page, and everything that places it. */
      cells: () =>
        imagesIn(host).map((img, i) => {
          const { width, visibility, paddingLeft, paddingRight } = (
            i === 0 ? firstCell(host) : secondCell(host)
          ).style
          const { objectPosition } = img.style
          return [
            img.getAttribute('src'),
            { width, visibility, paddingLeft, paddingRight, objectPosition },
          ]
        }),
      turn: async (to: Group, as = reading) => {
        reading = as
        rerender(view(to))
        await flush()
      },
      decode: async (...slots: number[]) => {
        for (const { src, done } of waiting) {
          if (slots.some((slot) => src === `/p/${slot}.png`)) done()
        }
        await flush()
      },
      /** Only the decode asked for last. */
      decodeNewest: async () => {
        waiting.at(-1)?.done()
        await flush()
      },
    }
  }

  const shapes = { pair: paired, spread, 'lone page': solo }
  type Shape = keyof typeof shapes
  const names = Object.keys(shapes) as Shape[]
  const turns = (['ltr', 'rtl'] as const).flatMap((reading) =>
    names.flatMap((from) =>
      names
        .filter((to) => to !== from)
        .map((to) => [from, to, reading] as const),
    ),
  )

  it.each(turns)(
    'from a %s to a %s, %s, moves nothing until the new pages are drawn, then is as if opened there',
    async (from, to, reading) => {
      const opened = turning(shapes[to], reading)
      await opened.decode(...shapes[to].slots)
      const there = opened.cells()

      const view = turning(shapes[from], reading)
      await view.decode(...shapes[from].slots)
      const before = view.cells()
      await view.turn(shapes[to])
      expect(view.cells()).toEqual(before)
      await view.decode(...shapes[to].slots)
      expect(view.cells()).toEqual(there)
    },
  )

  it('lays a group drawn on the way out as itself, not as the one turned to since', async () => {
    const opened = turning(paired, 'ltr')
    await opened.decode(0, 1)
    const asPair = opened.cells()

    const view = turning(spread, 'ltr')
    await view.decode(2, 3)
    await view.turn(paired)
    await view.turn(solo)
    await view.decode(0, 1)
    expect(view.cells()).toEqual(asPair)
  })

  // The page that stays draws nothing new, so it must not bring the new layout
  // in ahead of the page beside it.
  it('keeps a pair’s layout until the one page that changes is drawn', async () => {
    const view = turning(paired, 'ltr')
    await view.decode(0, 1)
    const before = view.cells()
    await view.turn({ slots: [0] })
    expect(view.cells()).toEqual(before)
    await view.decode(0)
    expect(view.cells()[1]?.[1]).toMatchObject({ visibility: 'hidden' })
  })

  // `b` while a turn is still loading: one cell's page changes, and it may come
  // before the other's. The cells then draw pages of two groups, and either
  // group's layout could hide the one asked for.
  it.each(
    (['ltr', 'rtl'] as const).flatMap((reading) =>
      names.map((from) => [from, reading] as const),
    ),
  )(
    'hides neither page while only one of a turn’s two is drawn, leaving a %s, %s',
    async (from, reading) => {
      const opened = turning({ slots: [4] }, reading)
      await opened.decode(4)
      const there = opened.cells()

      const view = turning(shapes[from], reading)
      await view.decode(...shapes[from].slots)
      const before = view.cells()
      await view.turn({ slots: [4, 5] })
      await view.turn({ slots: [4] })
      await view.decodeNewest()
      if (from === 'pair') {
        // The page still being left has not moved either.
        const left = view.cells().findIndex(([src]) => src !== '/p/4.png')
        expect(view.cells()[left]).toEqual(before[left])
      }
      const boxes = view.cells().map(([, style]) => {
        const { width, visibility } = style as {
          width: string
          visibility: string
        }
        return { width, visibility }
      })
      expect(boxes).toEqual(Array(2).fill({ width: '', visibility: '' }))
      await view.decode(4, 5)
      expect(view.cells()).toEqual(there)
    },
  )

  // Unbuffered, a page is on screen in the commit that asks for it, so its
  // layout has to be in that commit too. Read there, before any effect runs.
  it('lays an unbuffered turn out in the commit that makes it', () => {
    let host: HTMLElement | undefined
    const commits: (string | undefined)[][] = []
    function EachCommit() {
      useLayoutEffect(() => {
        if (host) {
          commits.push([
            imagesIn(host)[0]?.getAttribute('src') ?? undefined,
            secondCell(host).style.width,
          ])
        }
      })
      return null
    }
    const view = (group: Group) => (
      <>
        <GroupView {...props({ group, reading: 'ltr' })} />
        <EachCommit />
      </>
    )
    host = mount(view(spread))
    rerender(view(paired))
    expect(commits[0]).toEqual(['/p/0.png', ''])
  })

  // The direction moves a lone page to the other half and changes no picture,
  // so there is nothing to wait for, and the next turn leaves from there.
  it('moves a lone page at once when the direction is flipped, and keeps it there through the next turn', async () => {
    const view = turning(solo, 'ltr')
    await view.decode(7)
    const left = view.cells()
    await view.turn(solo, 'rtl')
    const right = view.cells()
    expect(right).not.toEqual(left)
    await view.turn(paired)
    expect(view.cells()).toEqual(right)
  })

  it('takes the new layout back at once when the reader turns back before it is drawn', async () => {
    const view = turning(paired, 'ltr')
    await view.decode(0, 1)
    const before = view.cells()
    await view.turn(spread)
    await view.turn(paired)
    expect(view.cells()).toEqual(before)
    await view.decode(2, 3)
    expect(view.cells()).toEqual(before)
  })
})
