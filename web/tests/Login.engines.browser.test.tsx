import { act, useState } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import '../src/index.css'
import { Login } from '../src/Login'
import { deferred } from './support/async'
import { focused } from './support/focused'
import { mount, rerender } from './support/mount'
import { coarseRulesOn } from './support/pointer'

/**
 * Firefox gives one test's page the window's focus at a time, and makes no
 * click of a key that reaches a button on any other. Where another page takes
 * it during the keys, the case is run again: its press was never made.
 */
const NO_WINDOW_FOCUS = 'the window lost focus while the keys were sent'
const pressAgain = { count: 3, condition: new RegExp(NO_WINDOW_FOCUS) }

/** The address can come once the page is drawn and a finger is on its way. */
it('adds the policy’s link under Start reading, and moves nothing', () => {
  const page = (privacyUrl?: string) => (
    <MemoryRouter>
      <Login onSignedIn={() => 'signed in'} demo privacyUrl={privacyUrl} />
    </MemoryRouter>
  )
  const host = mount(page())
  const places = () =>
    [...host.querySelectorAll('h1, p, button')].map((one) =>
      one.getBoundingClientRect().toJSON(),
    )
  const before = places()
  rerender(page('https://demo.example/privacy'))
  expect(places()).toEqual(before)

  const link = host.querySelector('a')?.getBoundingClientRect()
  const button = host.querySelector('button')?.getBoundingClientRect()
  expect(link?.top).toBeGreaterThan(button?.bottom ?? Infinity)
  expect(link?.bottom).toBeLessThanOrEqual(window.innerHeight)
})

it('gives the policy’s link 44 px to a finger, and leaves Start reading its own', () => {
  onTestFinished(coarseRulesOn())
  const host = mount(
    <MemoryRouter>
      <Login
        onSignedIn={() => 'signed in'}
        demo
        privacyUrl="https://demo.example/privacy"
      />
    </MemoryRouter>,
  )
  const link = host.querySelector('a')!
  const { left, width, top, height } = link.getBoundingClientRect()
  const at = (fromMiddle: number) =>
    document.elementFromPoint(left + width / 2, top + height / 2 + fromMiddle)
  expect(at(-21)).toBe(link)
  expect(at(21)).toBe(link)
  const button = host.querySelector('button')!
  const { bottom } = button.getBoundingClientRect()
  expect(document.elementFromPoint(left + width / 2, bottom - 1)).toBe(button)
})

/** Lower than the panel, as a phone on its side is with the browser's bars. */
it.each([
  ['a visit', '/', 'a'],
  ['the name and password', '/?sign-in', 'button'],
])(
  'scrolls to the last control and back to the top in a low window, asking for %s',
  async (_, address, last) => {
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))
    await page.viewport(568, 180)
    const host = mount(
      <MemoryRouter initialEntries={[address]}>
        <Login
          onSignedIn={() => 'signed in'}
          demo
          privacyUrl="https://demo.example/privacy"
        />
      </MemoryRouter>,
    )
    const control = host.querySelector<HTMLElement>(last)!
    const box = () => control.getBoundingClientRect()
    expect(box().bottom).toBeGreaterThan(window.innerHeight)
    control.focus()
    // Polled: WebKit scrolls to what takes the focus only some time later. An
    // engine may stop at a whole pixel, short of the control's fraction of one.
    await expect.poll(() => box().bottom).toBeLessThan(window.innerHeight + 1)
    expect(box().top).toBeGreaterThan(-1)

    // A script and a taken focus scroll a clipped page too; a person does not.
    const main = host.querySelector('main')!
    expect(getComputedStyle(main).overflowY).toBe('auto')
    main.scrollTop = 0
    const title = host.querySelector('h1')!.getBoundingClientRect()
    expect(title.top).toBeGreaterThanOrEqual(0)
  },
)

/**
 * In every engine: whether a click focuses a button, whether one that is held
 * loses focus, and what a key held down sends are each engine's own.
 */
describe('Login, on a server that lets visitors in, by the keyboard', {
  retry: pressAgain,
}, () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  /** What each visit asked for gets, held until the case gives it. */
  const visits = () => {
    const answers = [deferred<Response>(), deferred<Response>()]
    const fetchMock = vi.fn(() => {
      const answer = answers[fetchMock.mock.calls.length - 1]
      if (!answer) throw new Error('a third visit')
      return answer.promise
    })
    vi.stubGlobal('fetch', fetchMock)
    return { answers, fetchMock }
  }

  /** Two frames, for what an engine does only as it next draws. */
  const drawn = (first = () => {}) =>
    act(async () => {
      first()
      await new Promise(requestAnimationFrame)
      await new Promise(requestAnimationFrame)
    })

  /** Keys as a person's keyboard sends them, and what they start. */
  const type = async (keys: string) => {
    let lost = false
    const blurred = (event: FocusEvent) => {
      if (event.target === window) lost = true
    }
    window.focus()
    window.addEventListener('blur', blurred)
    try {
      await act(() => userEvent.keyboard(keys))
    } finally {
      window.removeEventListener('blur', blurred)
    }
    await drawn()
    if (lost) throw new Error(NO_WINDOW_FOCUS)
  }

  const demoPage = () => (
    <MemoryRouter>
      <Login onSignedIn={() => 'signed in'} demo />
    </MemoryRouter>
  )

  it.each([
    ['Enter', 429],
    ['a click', 503],
    ['Enter', 500],
  ])(
    'keeps focus on the button from %s until the visit is refused with a %i, and after',
    async (how, status) => {
      const { answers, fetchMock } = visits()
      const host = mount(demoPage())
      expect(focused()).toBe('Start reading')

      const button = host.querySelector('button')
      if (!button) throw new Error('no button')
      if (how === 'Enter') await type('{Enter}')
      else await act(() => userEvent.click(button))
      await drawn()
      expect(fetchMock).toHaveBeenCalledOnce()
      expect(focused()).toBe('Starting…')

      await drawn(() => answers[0]?.resolve(new Response(null, { status })))
      await expect
        .poll(() => host.querySelector('[role="alert"]'))
        .not.toBeNull()
      expect(focused()).toBe('Start reading')

      await type('{Enter}')
      expect(fetchMock).toHaveBeenCalledTimes(2)
    },
  )

  it.each([
    ['Enter', '{Enter}'],
    ['Enter held', '{Enter>4/}'],
    ['Space', '[Space]'],
    ['Space held', '[Space>4/]'],
  ])('starts one visit at one press of %s', async (_, keys) => {
    const { fetchMock } = visits()
    mount(demoPage())
    await type(keys)
    expect(fetchMock).toHaveBeenCalledOnce()
  })

  /**
   * Enter presses a button as it goes down, Space only as it comes up. So a
   * press of "Sign out" opens the page under a held Enter, and under a held
   * Space it opens at the key-down, as where a session is refused meanwhile.
   */
  it.each([
    ['Enter', '{Enter>4/}'],
    ['Space', '[Space>4/]'],
  ])(
    'starts none where %s is still held from before the page opened',
    async (key, keys) => {
      const { fetchMock } = visits()
      function SignedIn() {
        const [out, setOut] = useState(false)
        const leave = () => setOut(true)
        if (out) return demoPage()
        return (
          <button
            type="button"
            onClick={leave}
            onKeyDown={key === 'Space' ? leave : undefined}
          >
            Sign out
          </button>
        )
      }
      const host = mount(<SignedIn />)
      host.querySelector('button')?.focus()
      await type(keys)
      expect(focused()).toBe('Start reading')
      expect(fetchMock).not.toHaveBeenCalled()

      await type('{Enter}')
      expect(fetchMock).toHaveBeenCalledOnce()
    },
  )
})
