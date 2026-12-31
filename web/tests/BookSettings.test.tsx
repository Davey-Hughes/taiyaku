import { act } from 'react'
import { describe, expect, it, vi } from 'vitest'
import { BookSettings } from '../src/BookSettings.tsx'
import {
  drawnText,
  PAGE_WORDS,
  PAGES,
  TYPEFACE_WORDS,
  TYPEFACES,
} from '../src/bookSettings'
import {
  type BookLayoutPrefs,
  bookLayoutModule,
} from '../src/modules/bookLayout'
import { type BookTextPrefs, bookTextModule } from '../src/modules/bookText'
import { mount, rerender } from './support/mount'

const text: BookTextPrefs = { ...bookTextModule.defaults }
const layout: BookLayoutPrefs = { ...bookLayoutModule.defaults, paged: false }

type Props = Parameters<typeof BookSettings>[0]

function settings(over: Partial<Props> = {}) {
  return (
    <BookSettings
      visible
      text={text}
      layout={layout}
      japanese={false}
      onChange={vi.fn()}
      onReset={vi.fn()}
      onClose={vi.fn()}
      onAccount={vi.fn()}
      {...over}
    />
  )
}

/** The words a label shows, without the swatch's sample or the control itself. */
function wordsOf(label: Element): string {
  const copy = label.cloneNode(true) as Element
  for (const hidden of copy.querySelectorAll('[aria-hidden="true"], input'))
    hidden.remove()
  return copy.textContent?.trim() ?? ''
}

/** The one input whose label says `name`. */
function control(host: HTMLElement, name: string): HTMLInputElement {
  const found = [...host.querySelectorAll('input')].filter((input) =>
    [...(input.labels ?? [])].some((label) => wordsOf(label) === name),
  )
  if (found.length !== 1)
    throw new Error(`${found.length} controls named ${name}`)
  return found[0] as HTMLInputElement
}

function fontTrigger(host: HTMLElement): HTMLButtonElement {
  const found = host.querySelector<HTMLButtonElement>(
    'button.book-settings-select',
  )
  if (!found) throw new Error('no font button')
  return found
}

function button(host: HTMLElement, words: string): HTMLButtonElement {
  const found = [...host.querySelectorAll('button')].find(
    (b) => wordsOf(b) === words,
  )
  if (!found) throw new Error(`no button ${words}`)
  return found
}

/** The rows' names shown, in order. */
function rowNames(host: HTMLElement): string[] {
  return [...host.querySelectorAll('.book-settings-name')].map(wordsOf)
}

function slide(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(
    HTMLInputElement.prototype,
    'value',
  )?.set
  act(() => {
    setter?.call(input, value)
    input.dispatchEvent(new Event('input', { bubbles: true }))
  })
}

function key(el: HTMLElement, k: string) {
  act(() => {
    el.dispatchEvent(
      new KeyboardEvent('keydown', { key: k, bubbles: true, cancelable: true }),
    )
  })
}

const click = (el: HTMLElement) => act(() => el.click())

describe('BookSettings', () => {
  it('renders nothing while not visible', () => {
    const host = mount(settings({ visible: false }))
    expect(host.children.length).toBe(0)
  })

  it('shows all settings in one scrollable list without a More text options split', () => {
    const host = mount(settings({ japanese: true }))
    expect(rowNames(host)).toEqual([
      'Size',
      'Line spacing',
      'Theme',
      'Font',
      'Reading',
      'Page transition',
      'Margins',
      'Writing direction',
      'Justify text',
      'Indent paragraphs',
      'Chapters start on a new page',
      'Two pages side by side',
      'Furigana',
    ])
    const words = host.textContent ?? ''
    for (const gone of ['Motion', 'Keyboard help', 'More text options'])
      expect(words).not.toContain(gone)
    const size = control(host, 'Size')
    expect(size.value).toBe('18')
    expect([size.min, size.max, size.step]).toEqual(['12', '40', '1'])
    expect(host.textContent).toContain('18 px')
    const spacing = control(host, 'Line spacing')
    expect([spacing.min, spacing.max, spacing.step]).toEqual([
      '1.2',
      '2.2',
      '0.1',
    ])
    // The slider's own value text speaks the value; the drawn one is not read twice.
    for (const output of host.querySelectorAll('output'))
      expect(output.getAttribute('aria-hidden')).toBe('true')
  })

  it('offers all iOS-parity themes and fonts and hands each choice to onChange', () => {
    const onChange = vi.fn()
    const host = mount(
      settings({
        onChange,
        japanese: true,
        layout: { ...layout, paged: true },
      }),
    )

    const swatches = [
      ...host.querySelectorAll<HTMLInputElement>(
        '.book-settings-swatches input[type="radio"]',
      ),
    ]
    expect(swatches.map((el) => el.value)).toEqual([...PAGES])
    for (const page of PAGES) {
      expect(host.textContent).toContain(PAGE_WORDS[page])
    }

    const trigger = fontTrigger(host)
    click(trigger)
    const options = [
      ...host.querySelectorAll<HTMLButtonElement>('[role="option"]'),
    ]
    expect(options.map((o) => o.dataset.value)).toEqual([...TYPEFACES])
    expect(options.map((o) => o.textContent)).toEqual(
      TYPEFACES.map((id) => TYPEFACE_WORDS[id]),
    )

    slide(control(host, 'Size'), '24')
    expect(onChange).toHaveBeenLastCalledWith('book-text', 'textSize', 24)
    slide(control(host, 'Line spacing'), '2')
    expect(onChange).toHaveBeenLastCalledWith('book-text', 'lineSpacing', 2)
    click(control(host, 'Sage'))
    expect(onChange).toHaveBeenLastCalledWith('book-text', 'page', 'sage')
    const mincho = options.find((o) => o.dataset.value === 'shipporiMincho')
    expect(mincho).toBeDefined()
    click(mincho as HTMLElement)
    expect(onChange).toHaveBeenLastCalledWith(
      'book-text',
      'typeface',
      'shipporiMincho',
    )
    click(control(host, 'Scroll'))
    expect(onChange).toHaveBeenLastCalledWith('book-layout', 'paged', false)
    click(control(host, 'Fade'))
    expect(onChange).toHaveBeenLastCalledWith(
      'book-layout',
      'pageTransition',
      'fade',
    )
    click(control(host, 'Slide'))
    expect(onChange).toHaveBeenLastCalledWith(
      'book-layout',
      'pageTransition',
      'slide',
    )
    click(control(host, 'Wide'))
    expect(onChange).toHaveBeenLastCalledWith('book-text', 'margins', 'wide')
    click(control(host, 'Justify text'))
    expect(onChange).toHaveBeenLastCalledWith('book-text', 'justify', false)
    click(control(host, 'Chapters start on a new page'))
    expect(onChange).toHaveBeenLastCalledWith(
      'book-layout',
      'chapterBreaks',
      false,
    )
    click(control(host, 'Two pages side by side'))
    expect(onChange).toHaveBeenLastCalledWith('book-layout', 'twoPages', true)
    click(control(host, 'Furigana'))
    expect(onChange).toHaveBeenLastCalledWith('book-text', 'furigana', false)
  })

  it('offers Furigana and the writing direction only for a Japanese book', () => {
    const host = mount(settings({ japanese: false }))
    expect(rowNames(host)).not.toContain('Furigana')
    expect(rowNames(host)).not.toContain('Writing direction')

    rerender(
      settings({
        japanese: true,
        verticalIdle: 'not while editions are compared',
      }),
    )
    const direction = [...host.querySelectorAll('fieldset')].find(
      (set) => set.querySelector('legend')?.textContent === 'Writing direction',
    )
    expect(
      [...(direction?.querySelectorAll('label') ?? [])].map(wordsOf),
    ).toEqual(['Auto', 'Horizontal', 'Vertical'])
    expect(
      direction?.querySelector<HTMLInputElement>('input[value="auto"]')
        ?.checked,
    ).toBe(true)
    expect(direction?.disabled).toBe(true)
    const reason = document.getElementById(
      direction?.getAttribute('aria-describedby') ?? '',
    )
    expect(reason?.textContent).toBe('not while editions are compared')
    expect(control(host, 'Furigana').disabled).toBe(false)
  })

  it('sends the writing direction picked', () => {
    const onChange = vi.fn()
    const host = mount(settings({ japanese: true, onChange }))
    click(control(host, 'Vertical'))
    expect(onChange).toHaveBeenCalledWith(
      'book-text',
      'writingDirection',
      'vertical',
    )
  })

  it('disables Page transition, Two pages and Chapters start on a new page while reading scrolls, where none does anything', () => {
    const host = mount(
      settings({ twoPagesIdle: 'not while editions are compared' }),
    )
    const transition = [...host.querySelectorAll('fieldset')].find(
      (set) => set.querySelector('legend')?.textContent === 'Page transition',
    )
    expect(transition?.disabled).toBe(true)
    expect(
      document.getElementById(
        transition?.getAttribute('aria-describedby') ?? '',
      )?.textContent,
    ).toBe('only when reading in pages')
    for (const name of [
      'Two pages side by side',
      'Chapters start on a new page',
    ]) {
      const box = control(host, name)
      expect(box.disabled).toBe(true)
      expect(
        document.getElementById(box.getAttribute('aria-describedby') ?? '')
          ?.textContent,
      ).toBe('only when reading in pages')
    }
    rerender(settings({ layout: { ...layout, paged: true } }))
    expect(transition?.disabled).toBe(false)
    expect(control(host, 'Two pages side by side').disabled).toBe(false)
    expect(control(host, 'Chapters start on a new page').disabled).toBe(false)
  })

  it('draws a custom chevron beside the font picker and steps fonts live on arrow keys', () => {
    let current = { ...text, typeface: 'literata' }
    const onChange = vi.fn((_id: string, keyName: string, raw: unknown) => {
      if (keyName === 'typeface') {
        current = { ...current, typeface: String(raw) }
        rerender(settings({ text: current, onChange }))
      }
    })
    const host = mount(settings({ text: current, onChange }))
    const wrap = host.querySelector('.book-settings-select-wrap')
    const trigger = fontTrigger(host)
    expect(wrap?.contains(trigger)).toBe(true)
    const labelledBy = (trigger.getAttribute('aria-labelledby') ?? '')
      .split(/\s+/)
      .map((id) => document.getElementById(id)?.textContent)
    expect(labelledBy).toEqual(['Font', 'Literata'])
    expect(
      wrap?.querySelector('svg.book-settings-select-chevron'),
    ).not.toBeNull()

    // Stepping with arrow keys while closed updates live.
    key(trigger, 'ArrowDown')
    expect(onChange).toHaveBeenLastCalledWith(
      'book-text',
      'typeface',
      'ebGaramond',
    )
    key(trigger, 'ArrowUp')
    expect(onChange).toHaveBeenLastCalledWith(
      'book-text',
      'typeface',
      'literata',
    )

    // Opening the listbox and pressing arrow keys updates live on each press,
    // and Escape closes only the listbox back to the trigger.
    click(trigger)
    const list = host.querySelector<HTMLElement>('[role="listbox"]')
    expect(list).not.toBeNull()
    const active = document.activeElement as HTMLElement
    expect(active.dataset.value).toBe('literata')
    key(active, 'ArrowDown')
    expect(onChange).toHaveBeenLastCalledWith(
      'book-text',
      'typeface',
      'ebGaramond',
    )
    expect((document.activeElement as HTMLElement).dataset.value).toBe(
      'ebGaramond',
    )
    key(document.activeElement as HTMLElement, 'ArrowUp')
    expect(onChange).toHaveBeenLastCalledWith(
      'book-text',
      'typeface',
      'literata',
    )
    key(document.activeElement as HTMLElement, 'Escape')
    expect(host.querySelector('[role="listbox"]')).toBeNull()
    expect(document.activeElement).toBe(trigger)
  })

  it('disables Two pages side by side with the reason it cannot apply', () => {
    const host = mount(
      settings({
        twoPagesIdle: 'only while pages turn',
        layout: { ...layout, paged: true },
      }),
    )
    const two = control(host, 'Two pages side by side')
    expect(two.disabled).toBe(true)
    expect(
      document.getElementById(two.getAttribute('aria-describedby') ?? '')
        ?.textContent,
    ).toBe('only while pages turn')
  })

  it('takes an empty reason as none, leaving the switch on offer', () => {
    const host = mount(
      settings({ twoPagesIdle: '', layout: { ...layout, paged: true } }),
    )
    const two = control(host, 'Two pages side by side')
    expect(two.disabled).toBe(false)
    expect(two.hasAttribute('aria-describedby')).toBe(false)
  })

  it('shows a page no longer offered as Black, as drawnText draws it', () => {
    const host = mount(settings({ text: drawnText({ ...text, page: 'blue' }) }))
    expect(control(host, 'Black').checked).toBe(true)
    const raw = mount(settings({ text: { ...text, page: 'blue' } }))
    expect(control(raw, 'Black').checked).toBe(true)
  })

  it('resets through onReset and reaches Account…', () => {
    const onReset = vi.fn()
    const onAccount = vi.fn()
    const onClose = vi.fn()
    const host = mount(settings({ onReset, onAccount, onClose }))
    const head = host.querySelector('.reader-panel-head') as HTMLElement
    expect([...head.querySelectorAll('button')].map(wordsOf)).toEqual([
      'Account…',
      'Close',
    ])
    click(button(host, 'Account…'))
    expect(onAccount).toHaveBeenCalledOnce()
    expect(onClose).not.toHaveBeenCalled()
    click(button(host, 'Reset to defaults'))
    expect(onReset).toHaveBeenCalledOnce()
    click(button(host, 'Close'))
    expect(onClose).toHaveBeenCalledOnce()
  })

  it('closes on a press down and up on the scrim, not one that ends over the panel', () => {
    const onClose = vi.fn()
    const host = mount(settings({ onClose }))
    const dialog = host.querySelector('[role="dialog"]') as HTMLElement
    const panel = dialog.firstElementChild as HTMLElement
    const press = (upOver: Element) => {
      // jsdom has no hit test of its own; the release is over `upOver`.
      const before = document.elementFromPoint
      document.elementFromPoint = () => upOver
      act(() => {
        dialog.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }))
        dialog.dispatchEvent(new PointerEvent('pointerup', { bubbles: true }))
        dialog.dispatchEvent(new MouseEvent('click', { bubbles: true }))
      })
      document.elementFromPoint = before
    }
    press(panel)
    expect(onClose).not.toHaveBeenCalled()
    press(dialog)
    expect(onClose).toHaveBeenCalledOnce()
  })

  it('names the dialog Settings and carries the responsive side-dock class', () => {
    const host = mount(settings())
    const dialog = host.querySelector('[role="dialog"]') as HTMLElement
    const name = document.getElementById(
      dialog.getAttribute('aria-labelledby') ?? '',
    )?.textContent
    expect(name).toBe('Settings')
    expect(dialog.getAttribute('aria-modal')).toBe('true')
    expect(dialog.classList).toContain('reader-dialog')
    expect(dialog.classList).toContain('book-settings-dialog')
    expect(dialog.firstElementChild?.classList).toContain('reader-dialog-panel')
    expect(dialog.firstElementChild?.classList).toContain('book-settings')
  })
})
