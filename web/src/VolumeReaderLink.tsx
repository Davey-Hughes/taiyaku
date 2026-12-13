import { type ReactNode, useCallback, useLayoutEffect, useRef } from 'react'
import { Link } from 'react-router'
import { scheduleBookHover } from './bookHover'
import { useGate } from './gate'
import type { WorkCard } from './library'
import { readerLinkProps } from './readerLink'

export function VolumeReaderLink({
  work,
  children,
}: {
  work: WorkCard
  children: ReactNode
}) {
  const link = readerLinkProps(work)
  const who = useGate()?.who
  const viewer = who?.user_id
  const book =
    who?.can_stream && link.to.startsWith('/book/') ? work.slug : undefined
  const pending = useRef<(() => void) | undefined>(undefined)
  const cancel = useCallback(() => {
    pending.current?.()
    pending.current = undefined
  }, [])

  // Cancel in the same commit that removes the link or changes its viewer.
  useLayoutEffect(() => {
    if (book !== undefined && viewer !== undefined) return cancel
  }, [book, viewer, cancel])

  // The reader link's own handlers run first: dropped, a leave would not end
  // the chunk's dwell.
  return (
    <Link
      {...link}
      onPointerEnter={(event) => {
        link.onPointerEnter(event)
        if (
          book === undefined ||
          event.pointerType !== 'mouse' ||
          event.buttons
        )
          return
        pending.current = scheduleBookHover(book)
      }}
      onPointerLeave={(event) => {
        link.onPointerLeave(event)
        cancel()
      }}
      onPointerDown={(event) => {
        link.onPointerDown(event)
        cancel()
      }}
      onPointerCancel={cancel}
      onClick={cancel}
    >
      {children}
    </Link>
  )
}
