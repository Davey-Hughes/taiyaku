import { type MouseEvent, type PointerEvent, useRef } from 'react'

/**
 * A dialog's scrim handlers: `onClose` runs for a press that goes down *and*
 * comes up on the scrim (spec §9.2), never one that begins or ends on the
 * panel. Both ends come from `pointerdown`/`pointerup`, since `click` fires on
 * the two targets' common ancestor, the scrim for either mixed press. Pointer
 * only: the keyboard's ways out are Close, Escape and s (spec 2026-09-26 §3.3).
 */
export function useScrimDismiss(onClose: () => void) {
  const fromScrim = useRef(false)
  const upOnScrim = useRef(false)
  return {
    onPointerDown: (event: PointerEvent<HTMLElement>) => {
      fromScrim.current = event.target === event.currentTarget
    },
    onPointerUp: (event: PointerEvent<HTMLElement>) => {
      // A hit test, not the target: a touch is captured on `pointerdown`, so
      // its `pointerup` lands on the scrim wherever the finger lifts.
      upOnScrim.current =
        document.elementFromPoint(event.clientX, event.clientY) ===
        event.currentTarget
    },
    onClick: (event: MouseEvent<HTMLElement>) => {
      if (
        fromScrim.current &&
        upOnScrim.current &&
        event.target === event.currentTarget
      )
        onClose()
    },
  }
}
