import { act } from 'react'
import { MemoryRouter, useLocation } from 'react-router'
import { describe, expect, it, vi } from 'vitest'
import { mount, rerender } from './support/mount'
import {
  BOOK_LAYOUT_WORDS,
  BOOK_LAYOUTS,
  type BookLayout,
  PAGE_LAYOUT_WORDS,
  PAGE_LAYOUTS,
  PAGE_LAYOUTS_COMPARED,
  PAGED_WORDS,
} from '../src/layouts'
import { TopBar, type TopBarProps } from '../src/TopBar'

const props = (over: Partial<TopBarProps> = {}): TopBarProps => ({
  title: 'Dandadan',
  editionLine: 'Vol. 1 · Raw, monochrome',
  layouts: PAGE_LAYOUTS,
  layoutWords: PAGE_LAYOUT_WORDS,
  mode: 'single',
  onMode: vi.fn(),
  settingsOpen: false,
  onSettings: vi.fn(),
  onLeave: vi.fn(),
  ...over,
})

/** A button by its text — the word an icon button carries, visually hidden. */
const button = (host: ParentNode, text: string) =>
  [...host.querySelectorAll('button')].find(
    (b) => b.textContent === text,
  ) as HTMLButtonElement

/**
 * The bar at a reader's address under a router, its series 7, and its link
 * to that series with the path the router is at.
 */
function routed(over: Partial<TopBarProps>) {
  let path: string | undefined
  function Where() {
    path = useLocation().pathname
    return null
  }
  const host = mount(
    <MemoryRouter initialEntries={['/read/v1']}>
      <TopBar {...props({ series: { id: 7, title: 'Seven' }, ...over })} />
      <Where />
    </MemoryRouter>,
  )
  const link = host.querySelector('.reader-title-series') as HTMLAnchorElement
  return { link, path: () => path }
}

/**
 * Clicks `link` as `init` says, and says whether the click was left to the
 * link: its default not taken by the time it reaches the document, which
 * then takes it, since jsdom follows no link.
 */
function click(link: Element, init: MouseEventInit = {}): boolean {
  let left = false
  const reach = (event: Event) => {
    left = !event.defaultPrevented
    event.preventDefault()
  }
  document.addEventListener('click', reach)
  try {
    act(() => {
      link.dispatchEvent(
        new MouseEvent('click', { bubbles: true, cancelable: true, ...init }),
      )
    })
  } finally {
    document.removeEventListener('click', reach)
  }
  return left
}

/** The layout group's buttons, each as its name's text, hover text and pressed state. */
const layoutButtons = (host: ParentNode) =>
  [...host.querySelectorAll('[aria-label="Layout"] button')].map((b) => [
    b.textContent,
    b.getAttribute('title'),
    b.getAttribute('aria-pressed'),
  ])

describe('TopBar', () => {
  it('leaves for the library', () => {
    const onLeave = vi.fn()
    const host = mount(<TopBar {...props({ onLeave })} />)
    button(host, 'Library').click()
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it('names the way out by the word it is handed', () => {
    const onLeave = vi.fn()
    const host = mount(<TopBar {...props({ onLeave, leaveWord: 'Search' })} />)
    expect(host.querySelector('.reader-back')?.textContent).toBe('Search')
    button(host, 'Search').click()
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it('names the work and the edition on screen', () => {
    const host = mount(<TopBar {...props()} />)
    expect(host.querySelector('.reader-title-work')?.textContent).toBe(
      'Dandadan',
    )
    expect(host.querySelector('.reader-title-edition')?.textContent).toBe(
      'Vol. 1 · Raw, monochrome',
    )
  })

  it('leads the edition line with the series, linked to its page', () => {
    const host = mount(
      <MemoryRouter>
        <TopBar {...props({ series: { id: 41, title: 'Dandadan' } })} />
      </MemoryRouter>,
    )
    const line = host.querySelector('.reader-title-line') as HTMLElement
    expect(
      [...line.children].map((el) => [
        el.className,
        el.textContent,
        el.getAttribute('href'),
      ]),
    ).toEqual([
      ['reader-title-series', 'Dandadan', '/series/41'],
      ['reader-title-edition', ' · Vol. 1 · Raw, monochrome', null],
    ])
  })

  it('links to no series where it is handed none', () => {
    const host = mount(<TopBar {...props()} />)
    const line = host.querySelector('.reader-title-line') as HTMLElement
    expect(
      [...line.children].map((el) => [el.className, el.textContent]),
    ).toEqual([['reader-title-edition', 'Vol. 1 · Raw, monochrome']])
  })

  it('takes the way out on a plain click of the series name where the way out goes to that series page', () => {
    const onLeave = vi.fn()
    const { link, path } = routed({ onLeave, seriesLeaves: true })
    const left = click(link)
    expect([
      onLeave.mock.calls.length,
      path(),
      left,
      link.getAttribute('href'),
    ]).toEqual([1, '/read/v1', false, '/series/7'])
  })

  it('leaves a modified click and a click without seriesLeaves to the link', () => {
    const onLeave = vi.fn()
    const { link, path } = routed({ onLeave, seriesLeaves: true })
    const modified: [string, MouseEventInit][] = [
      ['ctrl', { ctrlKey: true }],
      ['meta', { metaKey: true }],
      ['shift', { shiftKey: true }],
      ['alt', { altKey: true }],
      ['middle', { button: 1 }],
    ]
    const seen = modified.map(([name, init]) => [
      name,
      click(link, init),
      path(),
    ])
    const plain = routed({ onLeave })
    click(plain.link)
    expect([seen, plain.path(), onLeave.mock.calls.length]).toEqual([
      modified.map(([name]) => [name, true, '/read/v1']),
      '/series/7',
      0,
    ])
  })

  it('shows the edition line alone until the title arrives', () => {
    const host = mount(
      <TopBar {...props({ title: undefined, editionLine: 'raw' })} />,
    )
    expect(host.querySelector('.reader-title-work')).toBeNull()
    expect(host.querySelector('.reader-title')?.textContent).toBe('raw')
  })

  it('marks the layout on screen pressed, and the other two not', () => {
    const host = mount(<TopBar {...props({ mode: 'two' })} />)
    expect(
      ['One page', 'Two pages', 'Scroll through the pages'].map((m) =>
        button(host, m).getAttribute('aria-pressed'),
      ),
    ).toEqual(['false', 'true', 'false'])
  })

  it('asks for the layout a button names', () => {
    const onMode = vi.fn()
    const host = mount(<TopBar {...props({ onMode })} />)
    button(host, 'Scroll through the pages').click()
    expect(onMode).toHaveBeenCalledWith('scroll')
  })

  it("names each of the page reader's layouts in words, its hover text the same words", () => {
    const host = mount(
      <TopBar
        editionLine="Raw"
        layouts={PAGE_LAYOUTS_COMPARED}
        layoutWords={PAGE_LAYOUT_WORDS}
        mode="compare"
        onMode={vi.fn()}
        settingsOpen={false}
        onSettings={vi.fn()}
        onLeave={vi.fn()}
      />,
    )
    expect(layoutButtons(host)).toEqual([
      ['One page', 'One page', 'false'],
      ['Two pages', 'Two pages', 'false'],
      ['Scroll through the pages', 'Scroll through the pages', 'false'],
      ['Compare editions', 'Compare editions', 'true'],
    ])
  })

  it("names each of the book reader's layouts and its paged switch in words, the switch's hover text saying whether it is on", () => {
    const bar = (paged: boolean) => (
      <TopBar
        editionLine="English"
        layouts={BOOK_LAYOUTS}
        layoutWords={BOOK_LAYOUT_WORDS}
        mode="scroll"
        onMode={vi.fn()}
        paged={paged}
        onPaged={vi.fn()}
        settingsOpen={false}
        onSettings={vi.fn()}
        onLeave={vi.fn()}
      />
    )
    const host = mount(bar(false))
    expect(layoutButtons(host)).toEqual([
      ['One edition', 'One edition', 'true'],
      ['Compare editions', 'Compare editions', 'false'],
      ['Interlinear', 'Interlinear', 'false'],
      ['Page turning', 'Page turning: off', 'false'],
    ])
    // The name stays put as the switch turns on; only its pressed state and
    // its hover text say so.
    rerender(bar(true))
    expect(layoutButtons(host).at(-1)).toEqual([
      'Page turning',
      'Page turning: on',
      'true',
    ])
  })

  it('names the paged switch in words where it is alone in the group', () => {
    const host = mount(
      <TopBar
        {...props({ layouts: undefined, paged: false, onPaged: vi.fn() })}
      />,
    )
    expect(layoutButtons(host)).toEqual([
      ['Page turning', 'Page turning: off', 'false'],
    ])
  })

  it('names the paged switch by `PAGED_WORDS`, the settings panel’s name for its checkbox', () => {
    // A word of the top bar's own fails here once it differs from the one the
    // settings panel reads.
    const host = mount(
      <TopBar
        {...props({ layouts: undefined, paged: false, onPaged: vi.fn() })}
      />,
    )
    expect(layoutButtons(host)).toEqual([
      [PAGED_WORDS, `${PAGED_WORDS}: off`, 'false'],
    ])
  })

  it('names the two-page switch in words while paged, its hover text saying whether it is on and its key', () => {
    const bar = (twoPages: boolean) => (
      <TopBar
        editionLine="English"
        layouts={BOOK_LAYOUTS}
        layoutWords={BOOK_LAYOUT_WORDS}
        mode="scroll"
        onMode={vi.fn()}
        paged
        onPaged={vi.fn()}
        twoPages={twoPages}
        onTwoPages={vi.fn()}
        twoPagesKey="F"
        settingsOpen={false}
        onSettings={vi.fn()}
        onLeave={vi.fn()}
      />
    )
    const host = mount(bar(false))
    expect(layoutButtons(host).slice(-2)).toEqual([
      ['Page turning', 'Page turning: on', 'true'],
      ['Two pages', 'Two pages: off (F)', 'false'],
    ])
    rerender(bar(true))
    expect(layoutButtons(host).at(-1)).toEqual([
      'Two pages',
      'Two pages: on (F)',
      'true',
    ])
  })

  it('draws no two-page switch while the text is not paged', () => {
    const host = mount(
      <TopBar
        {...props({
          layouts: undefined,
          paged: false,
          onPaged: vi.fn(),
          twoPages: true,
          onTwoPages: vi.fn(),
          twoPagesKey: 'F',
        })}
      />,
    )
    expect(layoutButtons(host)).toEqual([
      ['Page turning', 'Page turning: off', 'false'],
    ])
  })

  it('names no key in the two-page switch’s hover text where it is given none', () => {
    const host = mount(
      <TopBar
        {...props({
          layouts: undefined,
          paged: true,
          onPaged: vi.fn(),
          twoPages: false,
          onTwoPages: vi.fn(),
        })}
      />,
    )
    expect(layoutButtons(host).at(-1)).toEqual([
      'Two pages',
      'Two pages: off',
      'false',
    ])
  })

  it('says why the switch does nothing, holds it, and ignores clicks', () => {
    const onTwoPages = vi.fn()
    const host = mount(
      <TopBar
        {...props({
          layouts: undefined,
          paged: true,
          onPaged: vi.fn(),
          twoPages: true,
          onTwoPages,
          twoPagesIdle: 'not while editions are compared',
          twoPagesKey: 'F',
        })}
      />,
    )
    expect(layoutButtons(host).at(-1)).toEqual([
      'Two pages',
      'Two pages: on, not while editions are compared (F)',
      'true',
    ])
    const two = button(host, 'Two pages')
    expect(two.getAttribute('aria-disabled')).toBe('true')
    act(() => two.click())
    expect(onTwoPages).not.toHaveBeenCalled()
  })

  it('shows ⚙ its name and its key as hover text', () => {
    const host = mount(<TopBar {...props()} />)
    expect(button(host, 'Settings').getAttribute('title')).toBe('Settings (s)')
  })

  // One closed outline: rays, open strokes, would read as a sun.
  it('draws Settings as a gear', () => {
    const host = mount(<TopBar {...props()} />)
    const icon = button(host, 'Settings').querySelector('svg') as SVGElement
    expect(icon.querySelector('circle')?.getAttribute('r')).toBe('3')
    const outlines = [...icon.querySelectorAll('path')].map((path) =>
      path.getAttribute('d'),
    )
    expect(outlines).toEqual([expect.stringMatching(/^M[^Mm]*Z$/)])
  })

  it('opens settings, and says whether they are open', () => {
    const onSettings = vi.fn()
    const host = mount(<TopBar {...props({ onSettings })} />)
    expect(button(host, 'Settings').getAttribute('aria-expanded')).toBe('false')
    button(host, 'Settings').click()
    expect(onSettings).toHaveBeenCalledOnce()
    rerender(<TopBar {...props({ onSettings, settingsOpen: true })} />)
    expect(button(host, 'Settings').getAttribute('aria-expanded')).toBe('true')
  })

  it("docks at the reader's top edge, its height padded by the top safe area, over the page", () => {
    const host = mount(<TopBar {...props()} />)
    const bar = host.firstElementChild as HTMLElement
    expect(bar.classList.contains('reader-top-bar')).toBe(true)
    expect(bar.style.position).toBe('absolute')
    expect(bar.style.top).toBe('0px')
    expect(bar.style.height).toBe(
      'calc(var(--reader-top-bar) + var(--safe-top))',
    )
    expect(Number(bar.style.zIndex)).toBe(3)
  })

  it('takes the fade it is handed', () => {
    const host = mount(<TopBar {...props({ style: { opacity: 0 } })} />)
    expect((host.firstElementChild as HTMLElement).style.opacity).toBe('0')
  })

  it('keeps its five icons out of the accessibility tree', () => {
    const host = mount(<TopBar {...props()} />)
    const icons = [...host.querySelectorAll('svg')]
    expect(icons).toHaveLength(5)
    for (const icon of icons)
      expect(icon.getAttribute('aria-hidden')).toBe('true')
  })

  it('draws the layouts a reader offers, in its order, compare among them', () => {
    const onMode = vi.fn()
    const host = mount(
      <TopBar
        title="T"
        editionLine="English"
        layouts={['scroll', 'compare'] as const}
        layoutWords={BOOK_LAYOUT_WORDS}
        mode="scroll"
        onMode={onMode}
        settingsOpen={false}
        onSettings={vi.fn()}
        onLeave={vi.fn()}
      />,
    )
    const group = host.querySelector('[aria-label="Layout"]')
    expect(
      [...(group?.querySelectorAll('button') ?? [])].map((b) => b.textContent),
    ).toEqual(['One edition', 'Compare editions'])
    button(host, 'Compare editions').click()
    expect(onMode).toHaveBeenCalledWith('compare')
  })

  it('draws no layout group for a reader that has no layout', () => {
    const host = mount(<TopBar {...props({ layouts: undefined })} />)
    expect(host.querySelector('[aria-label="Layout"]')).toBeNull()
    expect(button(host, 'Library')).toBeDefined()
    expect(button(host, 'Settings')).toBeDefined()
  })

  it('renders no fullscreen button when fullscreen is omitted', () => {
    const host = mount(<TopBar {...props()} />)
    expect(host.querySelector('.reader-fullscreen')).toBeNull()
    expect(button(host, 'Enter fullscreen')).toBeUndefined()
    expect(button(host, 'Exit fullscreen')).toBeUndefined()
  })

  it('renders the fullscreen button before Settings when inactive and calls onToggle', () => {
    const onToggle = vi.fn()
    const host = mount(
      <TopBar {...props({ fullscreen: { active: false, onToggle } })} />,
    )
    const btn = host.querySelector(
      '.reader-icon-button.reader-fullscreen',
    ) as HTMLButtonElement
    expect(btn).not.toBeNull()
    expect(btn.nextElementSibling).toBe(button(host, 'Settings'))
    expect(btn.querySelector('.visually-hidden')?.textContent).toBe(
      'Enter fullscreen',
    )
    expect(btn.getAttribute('title')).toBe('Enter fullscreen (f)')
    expect(btn.getAttribute('aria-pressed')).toBe('false')
    const svg = btn.querySelector('svg') as SVGElement
    expect(svg).not.toBeNull()
    expect(svg.getAttribute('aria-hidden')).toBe('true')
    expect(svg.getAttribute('viewBox')).toBe('0 0 24 24')
    btn.click()
    expect(onToggle).toHaveBeenCalledOnce()
  })

  it('updates label, title, pressed state, and exit-corners SVG path when fullscreen is active', () => {
    const onToggle = vi.fn()
    const host = mount(
      <TopBar {...props({ fullscreen: { active: false, onToggle } })} />,
    )
    const enterPath = host
      .querySelector('.reader-fullscreen svg path')
      ?.getAttribute('d')

    rerender(<TopBar {...props({ fullscreen: { active: true, onToggle } })} />)
    const btn = host.querySelector(
      '.reader-icon-button.reader-fullscreen',
    ) as HTMLButtonElement
    expect(btn.querySelector('.visually-hidden')?.textContent).toBe(
      'Exit fullscreen',
    )
    expect(btn.getAttribute('title')).toBe('Exit fullscreen (f)')
    expect(btn.getAttribute('aria-pressed')).toBe('true')
    const exitPath = btn.querySelector('svg path')?.getAttribute('d')
    expect(exitPath).toBe('M9 4v5H4M15 4v5h5M20 15h-5v5M4 15h5v5')
    expect(exitPath).not.toBe(enterPath)
  })
})

describe('TopBar, its layouts as a menu', () => {
  const menuBar = (over: Partial<TopBarProps<BookLayout>> = {}) => (
    <TopBar<BookLayout>
      editionLine="English"
      layouts={BOOK_LAYOUTS}
      layoutWords={BOOK_LAYOUT_WORDS}
      layoutMenu
      mode="scroll"
      onMode={vi.fn()}
      paged={false}
      onPaged={vi.fn()}
      settingsOpen={false}
      onSettings={vi.fn()}
      onLeave={vi.fn()}
      {...over}
    />
  )
  const menuButton = (host: ParentNode) =>
    host.querySelector('[aria-haspopup="menu"]') as HTMLButtonElement
  const menu = (host: ParentNode) => host.querySelector('[role="menu"]')
  const items = (host: ParentNode) => [
    ...(menu(host)?.querySelectorAll<HTMLElement>('[role^="menuitem"]') ?? []),
  ]
  const item = (host: ParentNode, words: string) =>
    items(host).find((i) => i.textContent === words) as HTMLElement
  const opened = (host: ParentNode) => {
    act(() => menuButton(host).click())
  }
  const key = (on: Element, name: string) => {
    const event = new KeyboardEvent('keydown', {
      key: name,
      bubbles: true,
      cancelable: true,
    })
    act(() => {
      on.dispatchEvent(event)
    })
    return event
  }

  it('names its button by the layout on screen, and draws its menu closed', () => {
    const host = mount(menuBar({ mode: 'compare' }))
    const button = menuButton(host)
    // Named in context for a screen reader; shown as the layout alone.
    expect(button.textContent).toBe('Editions: Compare editions')
    expect(button.querySelector('.visually-hidden')?.textContent).toBe(
      'Editions: ',
    )
    expect(button.querySelector('.reader-layout-menu-words')?.textContent).toBe(
      'Compare editions',
    )
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(menu(host)).toBeNull()
    // The paged switch stays an icon of its own beside it.
    expect(layoutButtons(host)).toEqual([
      ['Page turning', 'Page turning: off', 'false'],
    ])
  })

  it('lists the layouts in their order, the one on screen checked, focus on it', () => {
    const host = mount(menuBar())
    expect(menuButton(host).textContent).toBe('Editions: One edition')
    opened(host)
    expect(menuButton(host).getAttribute('aria-expanded')).toBe('true')
    expect(
      items(host).map((i) => [
        i.getAttribute('role'),
        i.textContent,
        i.getAttribute('aria-checked'),
      ]),
    ).toEqual([
      ['menuitemradio', 'One edition', 'true'],
      ['menuitemradio', 'Compare editions', 'false'],
      ['menuitemradio', 'Interlinear', 'false'],
    ])
    expect(document.activeElement).toBe(item(host, 'One edition'))
  })

  it('asks for the layout chosen, and closes', () => {
    const onMode = vi.fn()
    const host = mount(menuBar({ onMode }))
    opened(host)
    act(() => item(host, 'Compare editions').click())
    expect(onMode).toHaveBeenCalledWith('compare')
    expect(menu(host)).toBeNull()
    expect(document.activeElement).toBe(menuButton(host))
  })

  it('moves among its items by arrow, round from the last to the first', () => {
    const host = mount(menuBar())
    opened(host)
    const at = () => document.activeElement?.textContent
    key(document.activeElement as Element, 'ArrowDown')
    expect(at()).toBe('Compare editions')
    key(document.activeElement as Element, 'End')
    expect(at()).toBe('Interlinear')
    key(document.activeElement as Element, 'ArrowDown')
    expect(at()).toBe('One edition')
    key(document.activeElement as Element, 'ArrowUp')
    expect(at()).toBe('Interlinear')
    key(document.activeElement as Element, 'Home')
    expect(at()).toBe('One edition')
  })

  it('opens on an arrow from its button', () => {
    const host = mount(menuBar({ mode: 'compare' }))
    menuButton(host).focus()
    key(menuButton(host), 'ArrowDown')
    expect(document.activeElement).toBe(item(host, 'Compare editions'))
  })

  it('closes on Escape, focus back on its button, and keeps the key from the reader', () => {
    const host = mount(menuBar())
    const heard = vi.fn()
    window.addEventListener('keydown', heard)
    try {
      opened(host)
      key(document.activeElement as Element, 'Escape')
    } finally {
      window.removeEventListener('keydown', heard)
    }
    expect(menu(host)).toBeNull()
    expect(document.activeElement).toBe(menuButton(host))
    expect(heard).not.toHaveBeenCalled()
  })

  it('stands over a docked panel while open, which the bar is level with', () => {
    const host = mount(menuBar())
    const bar = host.firstElementChild as HTMLElement
    opened(host)
    expect(Number(bar.style.zIndex)).toBe(4)
    key(document.activeElement as Element, 'Escape')
    expect(Number(bar.style.zIndex)).toBe(3)
  })

  it('closes on a press outside it', () => {
    const host = mount(menuBar())
    opened(host)
    act(() => {
      document.body.dispatchEvent(new Event('pointerdown', { bubbles: true }))
    })
    expect(menu(host)).toBeNull()
  })

  it('lists Hide translation where it is handed it, checked as it is, and toggles it', () => {
    const onToggle = vi.fn()
    const host = mount(
      menuBar({ mode: 'interlinear', hideTranslation: { on: true, onToggle } }),
    )
    opened(host)
    const hide = item(host, 'Hide translation')
    expect(hide.getAttribute('role')).toBe('menuitemcheckbox')
    expect(hide.getAttribute('aria-checked')).toBe('true')
    act(() => hide.click())
    expect(onToggle).toHaveBeenCalledOnce()
  })

  it('lists no Hide translation where it is handed none', () => {
    const host = mount(menuBar({ mode: 'interlinear' }))
    opened(host)
    expect(item(host, 'Hide translation')).toBeUndefined()
  })
})
