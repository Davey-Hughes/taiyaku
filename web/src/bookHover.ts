import { preloadBook } from './bookPreload'

// Only the latest mouse hover can express intent, even if an earlier leave is late.
let pending: (() => void) | undefined

export function cancelBookHover(): void {
  pending?.()
}

export function scheduleBookHover(work: string): (() => void) | undefined {
  cancelBookHover()
  if (document.hidden) return

  const cancel = () => {
    if (pending !== cancel) return
    pending = undefined
    clearTimeout(timer)
    document.removeEventListener('visibilitychange', visibilityChanged)
  }
  const visibilityChanged = () => {
    if (document.hidden) cancel()
  }
  const timer = setTimeout(() => {
    cancel()
    if (!document.hidden) preloadBook(work)
  }, 200)
  pending = cancel
  document.addEventListener('visibilitychange', visibilityChanged)
  return cancel
}
