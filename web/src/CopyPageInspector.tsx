/**
 * Modal page inspector for any copy or spare thumbnail on `/works/:slug`,
 * showing a 1200px detail page with keyboard/button navigation and a lazy
 * 200px filmstrip of surrounding pages.
 */
import { useEffect, useId, useLayoutEffect, useRef, useState } from 'react'
import { copyAssetVersion } from './assetVersion'
import { useBackdropClose } from './backdropClose'
import { copyPage } from './copies'
import { tabbablesIn } from './focus'
import { useGate } from './gate'
import { PathWithBreaks } from './PathWithBreaks'

export interface InspectedCopy {
  sha256: string
  label: string
  path: string
  pages: number
  initialPage?: number
  returnFocusTo?: HTMLElement | null
}

function clampPage(page: number, total: number): number {
  if (total <= 0) return 0
  return Math.max(0, Math.min(total - 1, page))
}

export function CopyPageInspector({
  copy,
  onClose,
}: {
  copy: InspectedCopy
  onClose: () => void
}) {
  const titleId = useId()
  const dialogRef = useRef<HTMLDivElement>(null)
  const activeThumbRef = useRef<HTMLButtonElement>(null)
  const onCloseRef = useRef(onClose)

  const totalPages = Math.max(0, copy.pages)
  const totalPagesRef = useRef(totalPages)
  const returnFocusRef = useRef(copy.returnFocusTo)
  useLayoutEffect(() => {
    onCloseRef.current = onClose
    totalPagesRef.current = totalPages
    returnFocusRef.current = copy.returnFocusTo
  }, [onClose, totalPages, copy.returnFocusTo])
  const assetVersions = useGate()?.who.asset_versions
  const [page, setPage] = useState(() =>
    clampPage(copy.initialPage ?? 0, totalPages),
  )
  const [failedKey, setFailedKey] = useState<string | undefined>()
  const [retryAttempt, setRetryAttempt] = useState(0)
  const [lastCopyKey, setLastCopyKey] = useState(
    `${copy.sha256}:${copy.initialPage ?? 0}:${totalPages}`,
  )
  const copyKey = `${copy.sha256}:${copy.initialPage ?? 0}:${totalPages}`
  if (lastCopyKey !== copyKey) {
    setLastCopyKey(copyKey)
    setPage(clampPage(copy.initialPage ?? 0, totalPages))
    setFailedKey(undefined)
  }
  const imageKey = `${copy.sha256}:${page}`
  const hasError = failedKey === imageKey

  useEffect(() => {
    const dialog = dialogRef.current
    if (!dialog) return
    const capturedActive =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null
    dialog.focus({ preventScroll: true })

    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault()
        event.stopPropagation()
        onCloseRef.current()
        return
      }
      const noModifier = !event.ctrlKey && !event.metaKey && !event.altKey
      if (event.key === 'ArrowLeft' && noModifier && !event.shiftKey) {
        event.preventDefault()
        setFailedKey(undefined)
        setPage((current) => Math.max(0, current - 1))
        return
      }
      if (event.key === 'ArrowRight' && noModifier && !event.shiftKey) {
        event.preventDefault()
        setFailedKey(undefined)
        setPage((current) => {
          const pages = totalPagesRef.current
          return pages === 0 ? 0 : Math.min(pages - 1, current + 1)
        })
        return
      }
      if (event.key === 'Tab' && noModifier) {
        const stops = tabbablesIn(dialog)
        if (stops.length === 0) {
          event.preventDefault()
          return
        }
        const first = stops[0]
        const last = stops[stops.length - 1]
        const active = document.activeElement
        const outside = !dialog.contains(active)
        const atEnd = event.shiftKey
          ? active === first || active === dialog
          : active === last
        if (!outside && !atEnd) return
        event.preventDefault()
        ;(event.shiftKey ? last : first).focus()
      }
    }

    document.addEventListener('keydown', onKeyDown, true)
    return () => {
      document.removeEventListener('keydown', onKeyDown, true)
      const priorFocus = returnFocusRef.current ?? capturedActive
      if (priorFocus?.isConnected && !dialog.contains(priorFocus)) {
        priorFocus.focus({ preventScroll: true })
      }
    }
  }, [])

  // biome-ignore lint/correctness/useExhaustiveDependencies: `page` is the trigger so the newly active context thumbnail scrolls into view.
  useEffect(() => {
    activeThumbRef.current?.scrollIntoView?.({
      block: 'nearest',
      inline: 'center',
    })
  }, [page])

  const backdrop = useBackdropClose(onClose)

  return (
    <div className="copy-inspector-backdrop" {...backdrop}>
      <div
        ref={dialogRef}
        className="copy-inspector-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        tabIndex={-1}
      >
        <header className="copy-inspector-head">
          <div className="copy-inspector-meta">
            <h2 id={titleId} className="copy-inspector-title" title={copy.path}>
              {copy.label}
            </h2>
            {copy.path !== copy.label && (
              <p className="copy-inspector-path" title={copy.path}>
                <PathWithBreaks path={copy.path} />
              </p>
            )}
          </div>
          <div className="copy-inspector-controls">
            <span className="copy-inspector-counter">
              {totalPages > 0 ? `Page ${page + 1} of ${totalPages}` : '0 pages'}
            </span>
            <button
              type="button"
              className="copy-inspector-close"
              aria-label="Close"
              onClick={onClose}
            >
              ×
            </button>
          </div>
        </header>

        {totalPages > 0 ? (
          <>
            <div className="copy-inspector-stage">
              <button
                type="button"
                className="copy-inspector-nav"
                aria-label="Previous page"
                disabled={page <= 0}
                onClick={() => {
                  setFailedKey(undefined)
                  setPage((current) => Math.max(0, current - 1))
                }}
              >
                <span aria-hidden="true">‹</span>
                <span className="copy-inspector-nav-label">Previous</span>
              </button>
              <div className="copy-inspector-frame">
                {hasError ? (
                  <div className="copy-inspector-error" role="alert">
                    <p>Could not load page {page + 1}.</p>
                    <button
                      type="button"
                      onClick={() => {
                        setFailedKey(undefined)
                        setRetryAttempt((n) => n + 1)
                        dialogRef.current?.focus({ preventScroll: true })
                      }}
                    >
                      Try again
                    </button>
                  </div>
                ) : (
                  <img
                    key={`${imageKey}:${retryAttempt}`}
                    className="copy-inspector-image"
                    src={copyPage(
                      copy.sha256,
                      page,
                      1200,
                      copyAssetVersion(
                        copy.sha256,
                        page,
                        assetVersions?.page,
                        copy.path,
                        assetVersions?.render_tags,
                      ),
                    )}
                    alt={`${copy.label}, page ${page + 1} of ${totalPages}`}
                    onError={() => {
                      setFailedKey(imageKey)
                    }}
                  />
                )}
              </div>
              <button
                type="button"
                className="copy-inspector-nav"
                aria-label="Next page"
                disabled={page + 1 >= totalPages}
                onClick={() => {
                  setFailedKey(undefined)
                  setPage((current) => Math.min(totalPages - 1, current + 1))
                }}
              >
                <span className="copy-inspector-nav-label">Next</span>
                <span aria-hidden="true">›</span>
              </button>
            </div>

            <div
              className="copy-inspector-strip"
              role="region"
              aria-label="Pages"
            >
              {Array.from({ length: totalPages }, (_, i) => (
                <button
                  key={i}
                  type="button"
                  ref={i === page ? activeThumbRef : undefined}
                  className="copy-inspector-thumb"
                  aria-label={`Page ${i + 1}`}
                  aria-current={i === page ? 'page' : undefined}
                  data-current={i === page ? '' : undefined}
                  onClick={() => {
                    setFailedKey(undefined)
                    setPage(i)
                  }}
                >
                  <img
                    src={copyPage(
                      copy.sha256,
                      i,
                      200,
                      copyAssetVersion(
                        copy.sha256,
                        i,
                        assetVersions?.page,
                        copy.path,
                        assetVersions?.render_tags,
                      ),
                    )}
                    alt=""
                    loading="lazy"
                    decoding="async"
                  />
                  <span className="copy-inspector-thumb-num">{i + 1}</span>
                </button>
              ))}
            </div>
          </>
        ) : (
          <p className="copy-inspector-empty">No pages in this copy.</p>
        )}
      </div>
    </div>
  )
}
