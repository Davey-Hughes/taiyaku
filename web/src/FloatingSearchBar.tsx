/**
 * Floating search bar mounted by `Shell` when `/` is pressed on a browse
 * screen where `Library`'s inline `SearchBar` is not mounted (such as a series
 * page, configuration screen, or while Select mode hides the inline bar).
 *
 * Uses the same `.search-box[data-floating]` styling and position as `SearchBar`
 * so both screens present one search bar, navigating to `/?q=…` on submit.
 */
import { type CSSProperties, useLayoutEffect, useRef, useState } from 'react'
import { useNavigate } from 'react-router'
import type { Narrow } from './library'
import { isEscapeBlur, librarySearchUrl } from './searchHotkey'

export interface FloatingSearchBarProps {
  /** The library or group a submitted search keeps to; `undefined` is every library. */
  narrow: Narrow | undefined
  placeholder: string
  top: number | undefined
  onClose: () => void
}

export function FloatingSearchBar({
  narrow,
  placeholder,
  top,
  onClose,
}: FloatingSearchBarProps) {
  const navigate = useNavigate()
  const [text, setText] = useState('')
  const inputRef = useRef<HTMLInputElement>(null)
  const closed = useRef(false)
  const closeOnce = () => {
    if (closed.current) return
    closed.current = true
    onClose()
  }

  useLayoutEffect(() => {
    inputRef.current?.focus({ preventScroll: true })
  }, [])

  const floatingStyle: CSSProperties | undefined =
    top !== undefined
      ? ({ '--floating-search-top': `${top}px` } as CSSProperties)
      : undefined

  return (
    <form
      className="floating-search-form"
      onSubmit={(event) => {
        event.preventDefault()
        if (text === '') {
          closeOnce()
          return
        }
        closeOnce()
        void navigate(librarySearchUrl(text, narrow))
      }}
    >
      <label
        className="search-box"
        data-floating=""
        style={floatingStyle}
        onBlur={(event) => {
          if (
            !event.currentTarget.contains(event.relatedTarget as Node | null)
          ) {
            closeOnce()
          }
        }}
      >
        <span className="visually-hidden">Search</span>
        <input
          ref={inputRef}
          type="search"
          value={text}
          placeholder={placeholder}
          onChange={(event) => setText(event.target.value)}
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
            event.preventDefault()
            closeOnce()
            event.currentTarget.blur()
          }}
        />
      </label>
    </form>
  )
}
