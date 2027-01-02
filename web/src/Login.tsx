import {
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type FormEvent,
  type KeyboardEvent,
} from 'react'
import { useSearchParams } from 'react-router'
import { login, startVisit } from './api'
import { FORM_QUERY } from './gate'
import { HeldButton } from './HeldButton'
import { messageOf, refusalOf } from './message'
import { useDocumentTitle } from './title'
import { Wordmark } from './Wordmark'

/**
 * The sign-in screen.
 *
 * **It owns the whole viewport rather than sitting over the reader**, which is
 * the one place this differs from `Settings` and `Help`. Those are opened
 * deliberately and dismissed back to a page that is still there; this is shown
 * because there is no page to go back to yet, and drawing it as a modal over an
 * empty reader would suggest there was something underneath.
 *
 * No `Secure`/cookie handling here and nothing that touches a token: the
 * session cookie is `HttpOnly`, so this component cannot read it and does not
 * try. What it knows is whether the server accepted the credentials.
 */

// The sign-in screen takes the theme like every screen inside `.library`
// (spec 2026-09-17 §2): paper or ink by the reader's choice, the title face
// for the wordmark, `--danger` for a refusal. Its controls are drawn by
// `styles/base.css`, whose rules reach this screen through the `login` class
// on the overlay, so what stays inline here is layout — and the accent on the
// one button that submits, or on the demo's that starts a visit.
//
// A hardcoded dark palette would hand a light-preference reader a dark
// screen, so `colourLiterals.test.ts` refuses any colour literal or system
// colour the guard counts in this file — a colour named in words would
// pass it.
const overlayStyle: CSSProperties = {
  position: 'fixed',
  inset: 0,
  display: 'flex',
  background: 'var(--bg)',
  zIndex: 30,
  overflow: 'auto',
}

// Centred by its margins: centred by the overlay, a panel higher than the
// window would have its top where no scrolling reaches.
const panelStyle: CSSProperties = {
  margin: 'auto',
  width: 'min(360px, 90vw)',
  padding: '32px 28px',
  borderTop: '1px solid var(--line)',
  borderBottom: '1px solid var(--line)',
}

// The wordmark draws itself (`Wordmark.tsx`, `styles/shell.css`); the
// heading around it drops its margin and, as the screen's h1 (O163), holds
// the h2 size.
const headingStyle: CSSProperties = {
  margin: 0,
  fontSize: 'var(--text-h2)',
}

const fieldStyle: CSSProperties = {
  display: 'block',
  boxSizing: 'border-box',
  width: '100%',
  marginTop: 6,
  padding: '8px 10px',
}

const labelStyle: CSSProperties = {
  display: 'block',
  marginTop: 16,
  fontSize: 'var(--text-ui)',
}

const errorStyle: CSSProperties = {
  marginTop: 16,
  color: 'var(--danger)',
  fontSize: 'var(--text-ui)',
}

const submitStyle: CSSProperties = {
  ...fieldStyle,
  marginTop: 24,
  borderColor: 'var(--accent)',
  background: 'var(--accent)',
  color: 'var(--on-accent)',
}

const copyStyle: CSSProperties = {
  margin: '16px 0 0',
}

// Under the panel and out of its flow. The address can come after the page is
// drawn (`Gate.tsx`), and the panel is centred, so a line added inside it would
// move the button from under a finger. `styles/shell.css` grows its target.
const privacyStyle: CSSProperties = {
  position: 'absolute',
  top: 'calc(100% + 10px)',
  left: 28,
  color: 'var(--muted)',
  fontSize: 'var(--text-ui)',
}

/** What the demo's page says where an accepted visit left no session. */
const NOT_KEPT =
  'This browser did not keep the sign-in. Allow cookies for this site and try again.'

/** What it says where the visit was made and its account could not be read. */
const NOT_READ =
  'The visit started, but the library could not be read. Reload the page.'

export interface LoginProps {
  /**
   * Called once the server has accepted, so `Gate` can ask `me()` again.
   * Where it returns a promise, the demo's page stays held until that settles.
   * One of `'signed in'` has opened what the gate guards, one of
   * `'signed out'` is a browser that did not keep the cookie, and any other is
   * an account that could not be read.
   */
  onSignedIn: () => unknown
  /**
   * The server lets a demo's visitors in, so the page offers a visit, and is
   * the name and password form only at `/?sign-in`.
   */
  demo?: boolean
  /** The policy a visitor can read before an account is made, where there is one. */
  privacyUrl?: string
}

export function Login({ onSignedIn, demo = false, privacyUrl }: LoginProps) {
  return (
    <main className="login" style={overlayStyle}>
      {demo ? (
        <DemoPage onSignedIn={onSignedIn} privacyUrl={privacyUrl} />
      ) : (
        <AccountForm onSignedIn={onSignedIn} />
      )}
    </main>
  )
}

/** A visit, or the form for whoever runs the demo, as the address asks. */
function DemoPage({
  onSignedIn,
  privacyUrl,
}: Pick<LoginProps, 'onSignedIn' | 'privacyUrl'>) {
  const [params] = useSearchParams()
  if (params.has(FORM_QUERY)) return <AccountForm onSignedIn={onSignedIn} />
  return <Visit onSignedIn={onSignedIn} privacyUrl={privacyUrl} />
}

/**
 * Turns down the key-down that Enter or Space goes on sending while it is held.
 * The page opens with focus on "Start reading", so Enter held on "Sign out"
 * would otherwise start another visit. No other key is touched: Tab held down
 * moves on from the button.
 */
const refuseHeldKey = (event: KeyboardEvent) => {
  if (event.repeat && (event.key === 'Enter' || event.key === ' '))
    event.preventDefault()
}

/** What a demo server offers whoever opens it: an account made at a press. */
function Visit({
  onSignedIn,
  privacyUrl,
}: Pick<LoginProps, 'onSignedIn' | 'privacyUrl'>) {
  useDocumentTitle('Demo')
  const copyId = useId()
  const [failure, setFailure] = useState<string | null>(null)
  // Held until the visitor's account is read or refused, not only until the
  // visit is made: a press in between would make a second account.
  const [busy, setBusy] = useState(false)
  // Beside `busy`, which holds the button only from the next render: a second
  // click before it would make a second account.
  const pressed = useRef(false)
  const startRef = useRef<HTMLButtonElement>(null)

  useLayoutEffect(() => {
    startRef.current?.focus()
  }, [])

  const start = () => {
    if (pressed.current) return
    pressed.current = true
    // Safari gives a button no focus when it is clicked, and takes it off
    // whatever had it, so what the button says next would not be read out.
    startRef.current?.focus()
    setBusy(true)
    setFailure(null)
    startVisit()
      .then(onSignedIn)
      .then((account) => {
        // Said, or the page would come back as it was, and each press at it
        // would make another account that nobody can reach.
        if (account === 'signed out') setFailure(NOT_KEPT)
        else if (account !== 'signed in') setFailure(NOT_READ)
      })
      .catch((why: unknown) => {
        setFailure(refusalOf(why, 'The visit was not started'))
      })
      .finally(() => {
        pressed.current = false
        setBusy(false)
      })
  }

  return (
    <div style={{ ...panelStyle, position: 'relative' }}>
      <h1 style={headingStyle}>
        <Wordmark />
      </h1>
      <p id={copyId} style={copyStyle}>
        Try taiyaku with a small library of public-domain books, comics and
        manga.
      </p>
      {failure === null ? null : (
        <p style={errorStyle} role="alert">
          {failure}
        </p>
      )}
      <HeldButton
        type="button"
        ref={startRef}
        style={submitStyle}
        held={busy}
        aria-describedby={copyId}
        onKeyDown={refuseHeldKey}
        onClick={start}
      >
        {busy ? 'Starting…' : 'Start reading'}
      </HeldButton>
      {privacyUrl === undefined ? null : (
        <a
          className="privacy"
          style={privacyStyle}
          href={privacyUrl}
          target="_blank"
          rel="noopener noreferrer"
        >
          Privacy policy
        </a>
      )}
    </div>
  )
}

/** The name and password form, which every server's sign-in page has. */
function AccountForm({ onSignedIn }: { onSignedIn: () => unknown }) {
  useDocumentTitle('Sign in')
  const [name, setName] = useState('')
  const [password, setPassword] = useState('')
  const [failure, setFailure] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const formRef = useRef<HTMLFormElement>(null)
  const assignedInitialFocus = useRef(false)

  useLayoutEffect(() => {
    if (assignedInitialFocus.current) return
    assignedInitialFocus.current = true
    // Read live values in case a password manager has already filled them.
    const inputs =
      formRef.current?.querySelectorAll<HTMLInputElement>('input:enabled')
    Array.from(inputs ?? [])
      .find((input) => input.value === '')
      ?.focus()
  }, [])

  const submit = (event: FormEvent) => {
    event.preventDefault()
    setBusy(true)
    // The previous failure is cleared on submit rather than on typing: a
    // message that vanishes as soon as a reader touches the field is gone
    // before they have finished reading it.
    setFailure(null)
    login(name, password)
      .then(() => {
        onSignedIn()
      })
      .catch((why: unknown) => {
        setFailure(messageOf(why))
      })
      .finally(() => {
        setBusy(false)
      })
  }

  return (
    <form ref={formRef} style={panelStyle} onSubmit={submit}>
      <h1 style={headingStyle}>
        <Wordmark />
      </h1>
      <label style={labelStyle}>
        Name
        {/*
            **`autoCapitalize` and `autoCorrect`, because an account name is
            compared byte for byte.** `user.name` is `TEXT NOT NULL UNIQUE`
            with no `COLLATE NOCASE`, so SQLite matches it under the default
            BINARY collation and `account::by_name`'s `WHERE name = ?1` finds
            nothing for `Local` when the account is `local`.

            iOS defaults a text input to `autocapitalize="sentences"`, which
            capitalises the first letter of an empty field. So every iPhone
            would type a name that could not match, on the one screen a reader
            cannot get past.
          */}
        <input
          style={fieldStyle}
          value={name}
          autoComplete="username"
          autoCapitalize="none"
          autoCorrect="off"
          spellCheck={false}
          onChange={(e) => {
            setName(e.target.value)
          }}
        />
      </label>
      <label style={labelStyle}>
        Password
        <input
          style={fieldStyle}
          type="password"
          value={password}
          autoComplete="current-password"
          onChange={(e) => {
            setPassword(e.target.value)
          }}
        />
      </label>
      {failure === null ? null : (
        <p style={errorStyle} role="alert">
          {failure}
        </p>
      )}
      <button type="submit" style={submitStyle} disabled={busy}>
        {busy ? 'Signing in…' : 'Sign in'}
      </button>
    </form>
  )
}
