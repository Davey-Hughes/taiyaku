/**
 * A demo's visitor starts in Compare editions, in both readers: seeing two
 * editions together is what the demo is there to show, and nobody is by to say
 * where to find it. It is where they start and no more, so a layout stored in
 * the browser wins over it.
 */
import { buildRegistry, type Registry } from './module'
import { bookLayoutModule } from './modules/bookLayout'
import { layoutModule } from './modules/layout'
import { loadPrefs, savePrefs } from './prefs'

const LAYOUTS = [layoutModule.id, bookLayoutModule.id]
const START = 'compare'

/** `registry` as a visitor's reader has it: its layout defaults to Compare editions. */
export function startingCompared(registry: Registry): Registry {
  return buildRegistry(
    registry.all().map((mod) =>
      LAYOUTS.includes(mod.id)
        ? {
            ...mod,
            defaults: { ...(mod.defaults as object), mode: START },
          }
        : mod,
    ),
  )
}

/**
 * `savePrefs` for a visitor's reader. A reader writes every setting as it
 * opens, chosen or not, and an account that signs in here next would find the
 * visitor's default as if it were its own choice. So Compare editions is left
 * out until the browser holds a layout for it to replace.
 */
export function saveVisitorPrefs(id: string, prefs: object): void {
  if (LAYOUTS.includes(id) && !('mode' in loadPrefs(id, {}))) {
    const { mode, ...rest } = prefs as { mode?: unknown }
    if (mode === START) {
      savePrefs(id, rest)
      return
    }
  }
  savePrefs(id, prefs)
}
