import type { ReaderModule } from '../module'

/** Declared intent string for toggling browser fullscreen, shared by both readers. */
export const TOGGLE_INTENT = 'fullscreen:toggle'

/** Fullscreen toggle key, shared by `TopBar` hover text and Help. */
export const TOGGLE_KEY = 'f'

/**
 * Fullscreen toggle keybinding with an empty preference slice so `Settings.tsx`
 * generates no empty section while `buildRegistry` still checks for key
 * collisions and Help documents the shortcut automatically.
 */
export const fullscreenModule: ReaderModule<Record<string, never>> = {
  id: 'fullscreen',
  label: 'Fullscreen',
  defaults: {},
  keys: [
    {
      key: TOGGLE_KEY,
      intent: TOGGLE_INTENT,
      label: 'enter or leave fullscreen',
    },
  ],
}
