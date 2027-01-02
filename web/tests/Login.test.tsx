import { act, StrictMode, useLayoutEffect } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { Login } from '../src/Login'
import { deferred } from './support/async'
import { press } from './support/input'
import { mount, rerender } from './support/mount'

const noop = () => {}

/** Type into an input the way a browser does, so React's state follows. */
const type = (input: HTMLInputElement, value: string) => {
  act(() => {
    const setter = Object.getOwnPropertyDescriptor(
      HTMLInputElement.prototype,
      'value',
    )?.set
    setter?.call(input, value)
    input.dispatchEvent(new Event('input', { bubbles: true }))
  })
}

const fields = (host: HTMLElement) => {
  const inputs = [...host.querySelectorAll('input')] as HTMLInputElement[]
  const [name, password] = inputs
  if (!name || !password) throw new Error('the form is missing its fields')
  return { name, password }
}

const submit = async (host: HTMLElement) => {
  const form = host.querySelector('form')
  if (!form) throw new Error('no form')
  await act(async () => {
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }))
    await Promise.resolve()
  })
}

describe('Login', () => {
  function Prefill({
    name,
    password,
    nameDisabled = false,
  }: {
    name: string
    password: string
    nameDisabled?: boolean
  }) {
    // A preceding layout effect can set DOM values before Login assigns focus.
    useLayoutEffect(() => {
      const inputs = fields(document.body)
      inputs.name.value = name
      inputs.password.value = password
      inputs.name.disabled = nameDisabled
    }, [name, password, nameDisabled])
    return null
  }

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it('focuses Name when the empty form opens', () => {
    const host = mount(<Login onSignedIn={noop} />)
    expect(document.activeElement).toBe(fields(host).name)
  })

  it.each([
    { reason: 'filled', name: 'davey' },
    { reason: 'disabled', name: '', nameDisabled: true },
  ])('focuses Password when Name is $reason', ({ name, nameDisabled }) => {
    const host = mount(
      <>
        <Prefill name={name} nameDisabled={nameDisabled} password="" />
        <Login onSignedIn={noop} />
      </>,
    )
    expect(document.activeElement).toBe(fields(host).password)
  })

  it('leaves focus alone when both credentials are filled', () => {
    mount(
      <>
        <Prefill name="davey" password="a password" />
        <Login onSignedIn={noop} />
      </>,
    )
    expect(document.activeElement).toBe(document.body)
  })

  it('keeps the reader’s focus on Password after typing and rerendering', () => {
    const host = mount(
      <StrictMode>
        <Login onSignedIn={noop} />
      </StrictMode>,
    )
    const { password } = fields(host)
    password.focus()
    type(password, 'a password')
    expect(document.activeElement).toBe(password)

    rerender(
      <StrictMode>
        <Login onSignedIn={() => {}} />
      </StrictMode>,
    )
    expect(document.activeElement).toBe(password)
  })

  it('sends what was typed and reports success upward', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValue(new Response(null, { status: 204 }))
    vi.stubGlobal('fetch', fetchMock)
    const onSignedIn = vi.fn()

    const host = mount(<Login onSignedIn={onSignedIn} />)
    const { name, password } = fields(host)
    type(name, 'davey')
    type(password, 'a password')
    await submit(host)

    expect(fetchMock).toHaveBeenCalledWith('/api/session', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ name: 'davey', password: 'a password' }),
    })
    expect(onSignedIn).toHaveBeenCalledOnce()
  })

  it('carries the class base.css scopes the theme’s controls to', () => {
    const host = mount(<Login onSignedIn={noop} />)
    expect(host.firstElementChild?.classList.contains('login')).toBe(true)
  })

  it('draws its heading’s wordmark as words, not as a link as the sidebar’s is', () => {
    const host = mount(<Login onSignedIn={noop} />)
    const heading = host.querySelector('h1')
    expect(heading?.querySelector('.wordmark')).not.toBeNull()
    expect(heading?.querySelector('a')).toBeNull()
    expect(heading?.closest('a')).toBeNull()
  })

  /**
   * The heading is the wordmark, and the 対訳 seal inside it is drawn for the
   * eye only — `aria-hidden` — so the heading's accessible name is `taiyaku`
   * alone. No testing-library here, so the name is computed as it comes out
   * for this markup: the heading's text, less every `aria-hidden` descendant.
   */
  it('names its heading taiyaku, not the seal beside it', () => {
    const host = mount(<Login onSignedIn={noop} />)
    const heading = host.querySelector('h1')
    if (!heading) throw new Error('no heading')
    expect(heading.textContent).toContain('対訳')

    // Neither attribute present: an `aria-label` here would give the heading
    // that value as its accessible name outright, and the text-content
    // computation below would never run at all — so this rules out the
    // heading being named "対訳" by a label rather than by its content.
    expect(heading.hasAttribute('aria-label')).toBe(false)
    expect(heading.hasAttribute('aria-labelledby')).toBe(false)

    const named = heading.cloneNode(true) as HTMLElement
    for (const hidden of named.querySelectorAll('[aria-hidden="true"]')) {
      hidden.remove()
    }
    expect(named.textContent?.trim()).toBe('taiyaku')
  })

  /**
   * A wrong password is shown here rather than routed on. Routing to the login
   * screen *from* the login screen is a loop that looks to a reader like
   * pressing the button did nothing at all.
   */
  it('shows why a sign-in failed and stays put', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue(new Response(null, { status: 401 })),
    )
    const onSignedIn = vi.fn()

    const host = mount(<Login onSignedIn={onSignedIn} />)
    const { password } = fields(host)
    password.focus()
    await submit(host)

    const alert = host.querySelector('[role="alert"]')
    expect(alert?.textContent).toMatch(/did not match/)
    expect(onSignedIn).not.toHaveBeenCalled()
    expect(host.querySelector('form')).not.toBeNull()
    expect(document.activeElement).toBe(password)
  })

  it('distinguishes being rate-limited from being wrong', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue(new Response(null, { status: 429 })),
    )
    const host = mount(<Login onSignedIn={noop} />)
    await submit(host)
    expect(host.querySelector('[role="alert"]')?.textContent).toMatch(
      /Too many attempts/,
    )
  })

  /**
   * The password field is a real password field. Not a style point: a browser's
   * password manager offers to save what it recognises, and `autoComplete`
   * decides whether it offers the right thing.
   */
  it('marks its fields so a password manager can fill them', () => {
    const host = mount(<Login onSignedIn={noop} />)
    const { name, password } = fields(host)
    expect(password.type).toBe('password')
    expect(name.autocomplete).toBe('username')
    expect(password.autocomplete).toBe('current-password')
  })

  /**
   * **An account name is compared byte for byte**, so a keyboard that helps
   * is a keyboard that locks the reader out. `user.name` is `TEXT NOT NULL
   * UNIQUE` with no `COLLATE NOCASE`, and `account::by_name`'s
   * `WHERE name = ?1` matches under SQLite's BINARY default. iOS capitalises
   * the first letter of an empty text field by default, so an iPhone would
   * type a name that could not match, on the one screen there is no way past.
   */
  it('stops a phone keyboard rewriting the account name', () => {
    const host = mount(<Login onSignedIn={noop} />)
    const { name, password } = fields(host)
    expect(name.getAttribute('autocapitalize')).toBe('none')
    expect(name.getAttribute('autocorrect')).toBe('off')
    // The attribute, not the property: jsdom does not reflect `spellcheck`.
    expect(name.getAttribute('spellcheck')).toBe('false')
    // Not on the password: it is never shown, a manager fills it, and iOS
    // does not autocapitalise a `type="password"` field in the first place.
    expect(password.getAttribute('autocapitalize')).toBeNull()
  })

  /** The previous failure clears on submit, not on the next keystroke. */
  it('keeps a failure on screen while the reader retypes', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue(new Response(null, { status: 401 })),
    )
    const host = mount(<Login onSignedIn={noop} />)
    await submit(host)
    expect(host.querySelector('[role="alert"]')).not.toBeNull()

    type(fields(host).password, 'trying again')
    expect(host.querySelector('[role="alert"]')).not.toBeNull()
  })

  it('is a main landmark with one h1, kept at the h2 size it was drawn at — O163', () => {
    const host = mount(<Login onSignedIn={noop} />)
    expect(host.firstElementChild?.tagName).toBe('MAIN')
    const h1s = [...host.querySelectorAll('h1')]
    expect(h1s).toHaveLength(1)
    expect(host.querySelector('h2')).toBeNull()
    // `base.css` sizes an `h1` a step up; the heading keeps the `h2` step.
    expect(h1s[0].style.fontSize).toBe('var(--text-h2)')
  })

  it('names its tab Sign in — O173', () => {
    document.title = 'stale'
    mount(<Login onSignedIn={noop} />)
    expect(document.title).toBe('Sign in — taiyaku')
  })
})

describe('Login, on a server that lets visitors in', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  const signedIn = () => 'signed in'
  const open = (onSignedIn: () => unknown = signedIn, address = '/') =>
    mount(
      <MemoryRouter initialEntries={[address]}>
        <Login onSignedIn={onSignedIn} demo />
      </MemoryRouter>,
    )
  /** The page's one button, whatever it says at the time. */
  const start = (host: HTMLElement) => {
    const [found, ...others] = host.querySelectorAll('button')
    if (!found || others.length > 0) throw new Error('not one button')
    return found
  }
  const isHeld = (host: HTMLElement) =>
    start(host).getAttribute('aria-disabled') === 'true'
  const alert = (host: HTMLElement) =>
    host.querySelector('[role="alert"]')?.textContent

  it('says what the demo is and focuses Start reading, its one button, with no field to fill', () => {
    const host = open()
    expect([...host.querySelectorAll('p')].map((p) => p.textContent)).toEqual([
      'Try taiyaku with a small library of public-domain books, comics and manga.',
    ])
    expect(
      [...host.querySelectorAll('button, a')].map((one) => one.textContent),
    ).toEqual(['Start reading'])
    expect(document.activeElement).toBe(start(host))
    expect(host.querySelector('input')).toBeNull()
    expect(host.querySelectorAll('h1 .wordmark')).toHaveLength(1)
    expect(host.firstElementChild?.matches('main.login')).toBe(true)
  })

  it('links to the privacy policy it is given, after Start reading, which keeps the focus', () => {
    const host = mount(
      <MemoryRouter>
        <Login
          onSignedIn={signedIn}
          demo
          privacyUrl="https://demo.example/privacy"
        />
      </MemoryRouter>,
    )
    const [button, link, ...others] = host.querySelectorAll('button, a')
    expect(others).toEqual([])
    expect(document.activeElement).toBe(button)
    expect(link.textContent).toBe('Privacy policy')
    expect(link.getAttribute('href')).toBe('https://demo.example/privacy')
    expect(link.getAttribute('target')).toBe('_blank')
    expect(link.getAttribute('rel')).toBe('noopener noreferrer')
  })

  it('asks for one visit, holds Start reading until the answer, and then reports success upward', async () => {
    const answer = deferred<Response>()
    const fetchMock = vi.fn(() => answer.promise)
    vi.stubGlobal('fetch', fetchMock)
    const onSignedIn = vi.fn(signedIn)
    const host = open(onSignedIn)

    expect(isHeld(host)).toBe(false)
    await press(start(host))
    expect(isHeld(host)).toBe(true)
    expect(onSignedIn).not.toHaveBeenCalled()

    await act(async () => {
      answer.resolve(new Response(null, { status: 204 }))
    })
    expect(fetchMock.mock.calls).toEqual([['/api/demo', { method: 'POST' }]])
    expect(onSignedIn).toHaveBeenCalledOnce()
  })

  it('says Starting… while the visit is made, and Start reading before and after', async () => {
    const answer = deferred<Response>()
    vi.stubGlobal('fetch', () => answer.promise)
    const host = open()
    const button = start(host)
    expect(button.textContent).toBe('Start reading')
    // As Safari leaves it when a button is clicked.
    button.blur()
    await press(button)
    expect(start(host).textContent).toBe('Starting…')
    expect(document.activeElement).toBe(button)

    await act(async () => {
      answer.resolve(new Response(null, { status: 503 }))
    })
    expect(start(host).textContent).toBe('Start reading')
    expect(document.activeElement).toBe(button)
  })

  it('describes Start reading by the sentence that says what the demo is', () => {
    const host = open()
    const id = start(host).getAttribute('aria-describedby')
    expect(id && document.getElementById(id)).toBe(host.querySelector('p'))
  })

  it.each([
    ['/', 'Demo — taiyaku'],
    ['/?sign-in', 'Sign in — taiyaku'],
  ])('names its tab at %s "%s"', (address, title) => {
    document.title = 'stale'
    open(signedIn, address)
    expect(document.title).toBe(title)
  })

  /** A browser presses a button at a key-down of Enter that nothing refuses. */
  it.each([
    ['Enter', true, true],
    [' ', true, true],
    ['Enter', false, false],
    [' ', false, false],
    ['Tab', true, false],
  ])(
    'at a key-down of "%s" with repeat %s, refuses it: %s',
    (key, repeat, refused) => {
      const event = new KeyboardEvent('keydown', {
        key,
        repeat,
        bubbles: true,
        cancelable: true,
      })
      start(open()).dispatchEvent(event)
      expect(event.defaultPrevented).toBe(refused)
    },
  )

  /**
   * Both clicks land before React draws the button disabled, and each would
   * make an account of its own.
   */
  it('asks for one visit when pressed twice in one frame', async () => {
    const answer = deferred<Response>()
    const fetchMock = vi.fn(() => answer.promise)
    vi.stubGlobal('fetch', fetchMock)
    const host = open()
    const pressed = start(host)
    await act(async () => {
      pressed.click()
      pressed.click()
    })
    expect(fetchMock).toHaveBeenCalledOnce()
  })

  it('holds Start reading until what the accepted visit started is over', async () => {
    const answer = deferred<Response>()
    vi.stubGlobal('fetch', () => answer.promise)
    const account = deferred<void>()
    const onSignedIn = vi.fn(() => account.promise)
    const host = open(onSignedIn)
    await press(start(host))
    await act(async () => {
      answer.resolve(new Response(null, { status: 204 }))
    })
    expect(onSignedIn).toHaveBeenCalledOnce()
    expect(isHeld(host)).toBe(true)

    await act(async () => {
      account.resolve()
    })
    expect(isHeld(host)).toBe(false)
  })

  it.each([429, 503])(
    'says the demo is busy on a %i, and lets Start reading be pressed again',
    async (status) => {
      const fetchMock = vi
        .fn()
        .mockResolvedValueOnce(new Response(null, { status }))
        .mockResolvedValueOnce(new Response(null, { status: 204 }))
      vi.stubGlobal('fetch', fetchMock)
      const onSignedIn = vi.fn(signedIn)
      const host = open(onSignedIn)
      await press(start(host))
      expect(alert(host)).toBe('The demo is busy. Try again later.')
      expect(isHeld(host)).toBe(false)
      expect(onSignedIn).not.toHaveBeenCalled()

      await press(start(host))
      expect(alert(host)).toBeUndefined()
      expect(onSignedIn).toHaveBeenCalledOnce()
    },
  )

  it('says the demo has ended on a 404', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue(new Response('not found', { status: 404 })),
    )
    const host = open()
    await press(start(host))
    expect(alert(host)).toBe('The demo has ended.')
  })

  it.each([
    ['signed in', undefined],
    [
      'signed out',
      'This browser did not keep the sign-in. Allow cookies for this site and try again.',
    ],
    [
      undefined,
      'The visit started, but the library could not be read. Reload the page.',
    ],
  ])(
    'where the accepted visit’s account comes back %s, says %s',
    async (came, said) => {
      vi.stubGlobal(
        'fetch',
        vi.fn().mockResolvedValue(new Response(null, { status: 204 })),
      )
      const host = open(async () => came)
      await press(start(host))
      expect(alert(host)).toBe(said)
      expect(isHeld(host)).toBe(false)
    },
  )

  it('says the server’s own sentence for any other refusal', async () => {
    vi.stubGlobal(
      'fetch',
      vi
        .fn()
        .mockResolvedValue(
          Response.json({ error: 'not from there' }, { status: 403 }),
        ),
    )
    const host = open()
    await press(start(host))
    expect(alert(host)).toBe('not from there')
  })

  it.each(['/?sign-in', '/?sign-in=', '/?sign-in=1', '/?show=unread&sign-in'])(
    'is the name and password form of any other server at %s, with Name focused',
    (address) => {
      const fetchMock = vi.fn()
      vi.stubGlobal('fetch', fetchMock)
      const host = open(noop, address)
      expect(document.activeElement).toBe(fields(host).name)
      expect(host.innerHTML).toBe(mount(<Login onSignedIn={noop} />).innerHTML)
      // A visit starts at a press alone, here as on the visit's own page.
      expect(fetchMock).not.toHaveBeenCalled()
    },
  )

  it.each(['/?signin', '/?q=sign-in', '/#sign-in'])(
    'offers a visit at %s, which does not ask for the form',
    (address) => {
      expect(open(noop, address).querySelector('form')).toBeNull()
    },
  )
})
