import { act, useState } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { userEvent } from 'vitest/browser'
import '../src/index.css'
import { Login } from '../src/Login'
import { deferred } from './support/async'
import { focused } from './support/focused'
import { mount } from './support/mount'

/**
 * Firefox gives one test's page the window's focus at a time, and makes no
 * click of a key that reaches a button on any other. Where another page takes
 * it during the keys, the case is run again: its press was never made.
 */
const NO_WINDOW_FOCUS = 'the window lost focus while the keys were sent'
const pressAgain = { count: 3, condition: new RegExp(NO_WINDOW_FOCUS) }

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
