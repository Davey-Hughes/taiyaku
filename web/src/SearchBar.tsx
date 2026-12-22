/**
 * The Library view's search box, at the top of the page beside View.
 *
 * **`?q=` is in the URL**, so a search is a link: the same reason `?library=`
 * and `?group=` are query parameters on the library screen rather than
 * component state. The library or group the view shows is the search's scope,
 * so a search narrowed to one is a link as well (spec F §3), and the sidebar
 * is what changes it.
 *
 * The label is visually hidden: the box sits alone in the page's heading row,
 * where its placeholder names the scope, and a screen reader is told "Search".
 * When invoked by `/` while scrolled past the top of the page, `Shell` marks
 * this same box `data-floating` so it detaches to the top of the viewport
 * without scrolling or mounting a second search field.
 */
import {
  type CSSProperties,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { useLocation, useSearchParams } from 'react-router'
import { boxStateOf, SEARCH_BOX_ID } from './searchHits'
import { isEscapeBlur } from './searchHotkey'
import { useFloatingSearch } from './shell'

/** The tag a navigation the box made carries in its state, if it has one. */
const tagOf = (state: unknown): string | undefined =>
  boxStateOf(state)?.searchBox

export function SearchBar({
  placeholder,
  onQueryEdit,
}: {
  placeholder: string
  /** Called synchronously before `?q=` updates when the user edits the field. */
  onQueryEdit?: (previous: string, next: string) => void
}) {
  const [params, setParams] = useSearchParams()
  const location = useLocation()
  const q = params.get('q') ?? ''
  const floatingSearch = useFloatingSearch()
  const floating = floatingSearch?.floating === true
  const pinned = !floating && floatingSearch?.pinned === true
  const positioned = floating || pinned
  const floatingStyle: CSSProperties | undefined =
    positioned &&
    (floatingSearch.top !== undefined ||
      floatingSearch.left !== undefined ||
      floatingSearch.width !== undefined)
      ? ({
          ...(floatingSearch.top !== undefined
            ? { '--floating-search-top': `${floatingSearch.top}px` }
            : {}),
          ...(floatingSearch.left !== undefined
            ? { '--floating-search-left': `${floatingSearch.left}px` }
            : {}),
          ...(floatingSearch.width !== undefined
            ? { '--floating-search-width': `${floatingSearch.width}px` }
            : {}),
        } as CSSProperties)
      : undefined

  const syncPinned = floatingSearch?.syncPinned
  // Re-sync desktop dock pinning when SearchBar mounts (e.g. exiting Select
  // mode on `/?q=…` at the top of the page).
  useLayoutEffect(() => {
    syncPinned?.()
  }, [syncPinned])

  // **The box draws its own text, not the URL's.** `BrowserRouter` commits a
  // location inside `startTransition`, so the URL's `q` lags the keystroke
  // that set it; a box drawn from it is put back to the older value by
  // React's controlled-input reset, and the next key lands on that.
  //
  // So `?q=` sets the text only on a change the box did not make (spec §2):
  // Back or Forward, a link, the redirect from `/search`. **Each change the
  // box makes is tagged** in the navigation's state, and `pending` holds the
  // tags it has issued that no committed location has carried yet. A
  // location carrying one is the box's own change arriving late — the router
  // can commit an earlier key's URL after the box has taken the next — so it
  // is not drawn, and it settles every tag issued before it. Any other
  // location replaces the text. A tag rather than the value, because the box
  // can ask for one value twice ("a", deleted, "a" again), and by value its
  // own late request and a link to the same query cannot be told apart. A tag
  // already settled, or one another mount of the box issued, is not pending,
  // so an entry Back restores is never taken for the box's own; the instance
  // part of the tag is what keeps a remounted box from matching an older
  // one's.
  const [text, setText] = useState(q)
  const [instance] = useState(() => Math.random().toString(36).slice(2))
  const issued = useRef(0)
  const pending = useRef<string[]>([])
  useEffect(() => {
    const tag = tagOf(location.state)
    const at = tag === undefined ? -1 : pending.current.indexOf(tag)
    if (at >= 0) {
      pending.current.splice(0, at + 1)
      return
    }
    pending.current = []
    setText(q)
  }, [location, q])
  return (
    <label
      className="search-box"
      data-floating={floating ? '' : undefined}
      data-pinned={pinned ? '' : undefined}
      style={floatingStyle}
      onBlur={(event) => {
        if (
          floating &&
          text === '' &&
          q === '' &&
          !event.currentTarget.contains(event.relatedTarget as Node | null)
        ) {
          floatingSearch.stopFloating()
        }
      }}
    >
      <span className="visually-hidden">Search</span>
      <input
        id={SEARCH_BOX_ID}
        type="search"
        value={text}
        placeholder={placeholder}
        onKeyDown={(event) => {
          if (
            !isEscapeBlur({
              key: event.key,
              isComposing: event.nativeEvent.isComposing,
              keyCode: event.nativeEvent.keyCode,
            })
          ) {
            return
          }
          // Keep the query text intact (`<input type="search">` clears on
          // Escape by default), drop the cursor from the box, and dismiss a
          // floating bar.
          event.preventDefault()
          event.currentTarget.blur()
          if (floating) floatingSearch.dismissFloating()
        }}
        onChange={(e) => {
          const previous = text
          const value = e.target.value
          onQueryEdit?.(previous, value)
          setText(value)
          issued.current += 1
          const tag = `${instance}:${issued.current}`
          pending.current.push(tag)
          // `replace`, not a push: typing six characters must not put six
          // entries in the reader's history for Back to walk out of. A copy
          // of the params rather than `{ q }`, so the library or group the
          // search is narrowed to stays in the URL while the box changes.
          const next = new URLSearchParams(params)
          if (value === '') next.delete('q')
          else next.set('q', value)
          setParams(next, { replace: true, state: { searchBox: tag } })
        }}
      />
    </label>
  )
}
