import { useCallback, useState } from 'react'
import { coverSizeOf, useBrowsePrefs } from './browseModule'
import { coverSizes, coverSources } from './library'

/** Deterministic jacket tone index (`0..5`) from `title`. */
function titleTone(title: string): number {
  let hash = 2166136261
  for (let i = 0; i < title.length; i++) {
    hash ^= title.charCodeAt(i)
    hash = Math.imul(hash, 16777619)
  }
  return (hash >>> 0) % 6
}

/**
 * A series cover, or a placeholder carrying its title — §8's third empty state.
 *
 * **A cold cover is the common first-run case, not an edge one.** Every scanned
 * series generates its cover on the first request for it, so the first visit to
 * a fresh library is exactly when one can 404 or time out — and a bare `<img>`
 * degrades to an empty box that says nothing and names nothing.
 *
 * The failure is remembered **by `src` rather than as a flag**, so a series
 * whose cover URL changes is retried rather than left broken for the life of
 * the page: `<li key={s.id}>` keeps this component mounted across a re-sort or
 * a chip, and a boolean set once would survive both.
 *
 * `alt=""` on the image and a visible title in the placeholder is not an
 * inconsistency: the `<a>` already carries `.title` as text, so a cover that
 * loads is decorative and an `alt` would have a screen reader say the name
 * twice. The placeholder's text is the *drawing*, standing in for artwork, and
 * `aria-hidden` keeps that from becoming the same repetition.
 *
 * **Three components draw it**: `SeriesGrid` — the library's series tiles and
 * search's hits — a series page's volume tiles, and the continue strip's
 * cards (`Library.tsx`'s `ContinueCard`). One copy, because the
 * failure-by-`src` rule and the empty `alt` are the kind of detail that
 * survives in one file and drifts in two.
 *
 * **`src` is a cover address the server sent**, and the image is offered at
 * three sizes (`library.ts`'s `coverSources`, O133), of which the browser
 * fetches the one the cover's drawn width (`coverSizes`) and the screen's
 * density need. The failure is still remembered by that address: if the
 * one fetched fails, the placeholder stands in for the cover, whichever
 * size it was. A `null` one is no cover at all, so the placeholder is drawn
 * at once and no image is asked for.
 */
export function Cover({
  src,
  title,
  author,
  eager,
}: {
  src: string | null
  title: string
  author?: string
  /**
   * For a cover on its page's first screen (`library.ts`'s
   * `firstScreenCovers`): a lazy image loads only once it is in view, so a
   * page drawn hidden would show its first screen's covers missing when
   * revealed.
   */
  eager?: boolean
}) {
  const [failed, setFailed] = useState<string | null>(null)
  const attach = useCallback(
    (image: HTMLImageElement | null) => {
      // A server-rendered cover can finish before React attaches onError.
      // A tiny responsive image can also round down to zero after density
      // correction, so only a decode rejection confirms failure.
      if (!image?.complete || image.naturalWidth !== 0) return
      const candidate = image.currentSrc
      let attached = true
      void image.decode().catch(() => {
        // A pending replacement may leave the old candidate in currentSrc.
        if (
          attached &&
          image.currentSrc === candidate &&
          image.complete &&
          image.naturalWidth === 0
        ) {
          setFailed(src)
        }
      })
      return () => {
        attached = false
      }
    },
    [src],
  )
  const size = coverSizeOf(useBrowsePrefs())
  const byline = author?.trim()
  if (src === null || failed === src)
    return (
      <span
        className="cover-missing"
        data-tone={titleTone(title)}
        aria-hidden="true"
      >
        {/* Elements of their own, so a list can keep children out of the
            browser's scroll anchoring (`.continue .cover-missing > span`):
            centred text moves with the placeholder's height, and only an
            element can be excluded. */}
        <span className="cover-missing-title">{title}</span>
        {byline && <span className="cover-missing-author">{byline}</span>}
      </span>
    )
  const sources = coverSources(src)
  return (
    <img
      // A ref attaching for a new URL must not see the previous request.
      key={src}
      ref={attach}
      src={sources.src}
      srcSet={sources.srcSet}
      sizes={coverSizes(size)}
      alt=""
      loading={eager ? 'eager' : 'lazy'}
      onError={() => {
        setFailed(src)
      }}
    />
  )
}
