import { describe, expect, it } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import { BookSettings } from '../src/BookSettings.tsx'
import '../src/index.css'
import type { ReaderModule } from '../src/module'
import { bookLayoutModule } from '../src/modules/bookLayout'
import { bookTextModule } from '../src/modules/bookText'
import { Settings } from '../src/Settings'
import { channels } from './support/colour'
import { mount, unmount } from './support/mount'

/**
 * The reader's panels and bars as each engine draws them (`IN_EVERY_ENGINE`
 * in `vite.config.ts`): the blur has its own implementation, and its own
 * condition, in each. Plain markup with the real classes, so that every panel
 * is here at once, but for the two settings panels where their own words are
 * pressed: each engine has its own rules for what a press selects.
 */

const PANELS = [
  'reader-top-bar',
  'reader-bottom-bar',
  'reader-banner',
  'book-columns-bar',
  'docked-panel',
  'reader-dialog-panel',
]

/** Ink's `--bg`, opaque. */
const PANEL = 'rgb(21, 19, 15)'

const DESKTOP = [1440, 900] as const
const PHONE = [390, 844] as const

function found(host: HTMLElement, selector: string): HTMLElement {
  const el = host.querySelector<HTMLElement>(selector)
  if (!el) throw new Error(`no ${selector}`)
  return el
}

const idle = () => {}

/**
 * A module with a text field and a switch. A press on the text field's name
 * selects the field's own value in Firefox, so the switch's is pressed.
 */
const NAMED: ReaderModule<{ name: string; shown: boolean }> = {
  id: 'named',
  label: 'Named',
  defaults: { name: 'two words', shown: true },
}

/** What a real triple click on `el` leaves selected. */
async function tripleClicked(el: HTMLElement): Promise<string> {
  getSelection()?.removeAllRanges()
  await userEvent.tripleClick(el)
  return getSelection()?.toString().trim() ?? ''
}

describe('the reader’s panels and bars', () => {
  it.each([DESKTOP, PHONE])(
    'blurs every panel and bar at %i by %i',
    async (width, height) => {
      await page.viewport(width, height)
      const host = mount(
        <div className="reader">
          {PANELS.map((name) => (
            <div key={name} className={name} />
          ))}
        </div>,
      )
      const drawn = PANELS.map((name) => {
        const style = getComputedStyle(found(host, `.${name}`))
        return {
          name,
          alpha: Number(channels(style.backgroundColor).a.toFixed(2)),
          blur: style.backdropFilter,
        }
      })
      expect(drawn).toEqual(
        PANELS.map((name) => ({
          name,
          alpha: 0.84,
          blur: 'blur(28px) saturate(1.2)',
        })),
      )
    },
  )

  it('keeps the editions menu opaque inside the blurred bar', async () => {
    await page.viewport(...DESKTOP)
    const host = mount(
      <div className="reader">
        <div className="reader-top-bar">
          <div className="reader-layout-menu">
            <div className="reader-layout-menu-list" />
          </div>
        </div>
      </div>,
    )
    const list = getComputedStyle(found(host, '.reader-layout-menu-list'))
    expect(list.backgroundColor).toBe(PANEL)
  })

  it('hides what scrolls under the look-up’s head at phone size', async () => {
    await page.viewport(...PHONE)
    const host = mount(
      <div
        className="reader book-reader"
        style={{ position: 'fixed', inset: 0 }}
      >
        <div className="docked-panel book-lookup-panel" data-side="top">
          <div className="reader-panel-head">
            <strong className="reader-panel-title">word</strong>
          </div>
          <div style={{ flex: 'none', height: 2000 }}>an answer</div>
        </div>
      </div>,
    )
    const panel = found(host, '.docked-panel')
    const head = found(host, '.reader-panel-head')
    panel.scrollTop = 200
    expect(panel.scrollTop, 'the panel scrolls').toBe(200)

    const box = head.getBoundingClientRect()
    const frame = panel.getBoundingClientRect()
    const top = frame.top + panel.clientTop
    const left = frame.left + panel.clientLeft
    const right = left + panel.clientWidth
    expect(Math.abs(box.top - top), `head at ${box.top}`).toBeLessThan(0.5)
    expect(Math.abs(box.left - left), `from ${box.left}`).toBeLessThan(0.5)
    expect(Math.abs(box.right - right), `to ${box.right}`).toBeLessThan(0.5)
    expect(panel.scrollWidth, 'nothing to scroll sideways').toBe(
      panel.clientWidth,
    )
    expect(getComputedStyle(head).backgroundColor).toBe(PANEL)
    const on = document.elementFromPoint(
      box.left + box.width / 2,
      box.top + box.height / 2,
    )
    expect(head.contains(on), `${on?.outerHTML.slice(0, 80)}`).toBe(true)
  })

  it('lightens quiet words in a panel and nowhere else', async () => {
    await page.viewport(...DESKTOP)
    const host = mount(
      <div className="reader">
        <p className="reader-muted">on the page</p>
        <div className="docked-panel">
          <p className="reader-muted">in a panel</p>
        </div>
      </div>,
    )
    const colour = (selector: string) =>
      getComputedStyle(found(host, selector)).color
    expect(colour('.docked-panel > .reader-muted')).toBe('rgb(172, 162, 143)')
    expect(colour('.reader > .reader-muted')).toBe('rgb(166, 155, 135)')
  })

  it('lets no word of either settings panel be selected', async () => {
    await page.viewport(...DESKTOP)
    const book = mount(
      <div className="reader book-reader">
        <BookSettings
          visible
          text={bookTextModule.defaults}
          layout={bookLayoutModule.defaults}
          japanese={false}
          onChange={idle}
          onReset={idle}
          onClose={idle}
          onAccount={idle}
        />
      </div>,
    )
    const taken = [
      await tripleClicked(found(book, '.reader-panel-title')),
      // Not a label, whose words WebKit selects on no press.
      await tripleClicked(
        found(book, '.book-settings-inline > .book-settings-name'),
      ),
    ]
    unmount(book)
    const comic = mount(
      <div className="reader">
        <Settings
          visible
          modules={[NAMED as ReaderModule<unknown>]}
          prefs={{}}
          onChange={idle}
          onReset={idle}
          onClose={idle}
          onAccount={idle}
        />
      </div>,
    )
    taken.push(
      await tripleClicked(found(comic, '.reader-panel-title')),
      // Not a label either.
      await tripleClicked(found(comic, '.reader-section-title')),
      await tripleClicked(found(comic, 'label:has([type="checkbox"]) > span')),
    )
    expect(taken).toEqual(['', '', '', '', ''])

    const field = found(comic, 'input[type="text"]') as HTMLInputElement
    field.setSelectionRange(0, 0)
    await userEvent.tripleClick(field)
    expect([field.selectionStart, field.selectionEnd]).toEqual([
      0,
      field.value.length,
    ])
  })

  // A key's secret is copied from there.
  it('leaves Account’s words selectable', async () => {
    await page.viewport(...DESKTOP)
    const host = mount(
      <div className="reader">
        <div className="reader-dialog">
          <div className="reader-dialog-panel">
            <p>a secret</p>
          </div>
        </div>
      </div>,
    )
    expect(await tripleClicked(found(host, 'p'))).toBe('a secret')
  })
})
