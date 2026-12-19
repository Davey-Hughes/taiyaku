/**
 * Initial grounds drawn by `routeChunks.ts` while each route's own chunk is
 * fetching, using only entry-chunk modules so a fast chunk reveals only the
 * settled chrome and a slow one shows `Loading…` at `WAIT_DRAWN_AFTER_MS`.
 */
import type { ReactNode } from 'react'
import { Link, useLocation } from 'react-router'
import { activeConfigTab, TABS } from './config'
import { useGate } from './gate'
import { useDrawnWait } from './hooks'
import { PageHeader, PageLoading } from './settingsLayout'

export function ComicReaderGround(): ReactNode {
  // `.reader-route` already grounds the comic reader black from frame 1.
  return null
}

export function BookReaderGround(): ReactNode {
  // Matches `BookReader`'s initial busy root so the page stays black from frame 1.
  return <main className="reader book-reader" aria-busy="true" />
}

export function ConfigGround(): ReactNode {
  const shown = activeConfigTab(useLocation().pathname)
  const loadingDrawn = useDrawnWait(true)
  return (
    <div className="config">
      <h1 className="visually-hidden">Configuration</h1>
      <nav className="config-nav" aria-label="Configuration">
        <ul>
          {TABS.map((tab) => (
            <li key={tab.path}>
              <Link
                to={`/config/${tab.path}`}
                aria-current={tab === shown ? 'page' : undefined}
              >
                {tab.label}
              </Link>
            </li>
          ))}
        </ul>
      </nav>
      <PageLoading drawn={loadingDrawn} />
    </div>
  )
}

export function ProposalsGround(): ReactNode {
  const show = useGate()?.who.admin !== false
  const loadingDrawn = useDrawnWait(show)
  if (!show) return null
  return (
    <div className="proposals">
      <h1>Proposals</h1>
      <PageLoading drawn={loadingDrawn} />
    </div>
  )
}

export function AccountGround({
  placement,
}: {
  placement?: 'page' | 'panel'
}): ReactNode {
  const show = placement === 'page'
  const loadingDrawn = useDrawnWait(show)
  if (!show) return null
  return (
    <section className="account" aria-label="Account">
      <PageHeader level={1} title="Account" />
      <PageLoading drawn={loadingDrawn} />
    </section>
  )
}

export function AboutGround(): ReactNode {
  return (
    <section className="about" aria-label="About">
      <PageHeader level={1} title="About" />
      <PageLoading drawn={useDrawnWait(true)} />
    </section>
  )
}

export function LicenceGround(): ReactNode {
  return (
    <section className="about licence" aria-label="Licence">
      <PageHeader
        level={1}
        title="Licence"
        back={{ to: '/about', label: 'About' }}
      />
      <PageLoading drawn={useDrawnWait(true)} />
    </section>
  )
}
