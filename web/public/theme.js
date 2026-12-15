/*
 * The stored theme, applied before first paint (spec 2026-09-17 §3): without
 * it, a reader who picked Ink on a light-mode OS sees paper while the modules
 * load. theme.test.ts runs it against theme.ts's loadTheme and applyTheme.
 *
 * A file and not inline, because the server's policy runs no inline script
 * (O277). A classic script in <head> still runs before the body is parsed.
 *
 * Wrapped in a function called at once, so `choice` is a local and not a
 * global on `window`.
 */
;(() => {
  try {
    const choice = JSON.parse(
      localStorage.getItem('taiyaku.prefs.theme'),
    ).choice
    if (choice === 'paper' || choice === 'ink') {
      document.documentElement.setAttribute('data-theme', choice)
    }
  } catch (_) {}

  // The document can enter history even if the app module never loads. Look
  // for the marked root at the history event, after the body has been parsed.
  function conceal(event) {
    if (!event.persisted) return false
    var root = document.querySelector('#root[data-protected-document]')
    if (!root) return false
    root.hidden = true
    return true
  }

  window.addEventListener('pagehide', conceal)
  window.addEventListener('pageshow', (event) => {
    if (conceal(event)) window.location.reload()
  })

  function showStartupFailure() {
    const message = document.createElement('main')
    const heading = document.createElement('h1')
    heading.textContent = 'taiyaku could not start'
    const reload = document.createElement('button')
    reload.type = 'button'
    reload.textContent = 'Reload'
    reload.addEventListener('click', () => {
      window.location.reload()
    })
    message.append(heading, reload)

    // Keep the history guard's marker while hiding controls that cannot work.
    const root = document.getElementById('root')
    if (root) root.hidden = true
    document.body.prepend(message)
  }

  function startupFailed(event) {
    // Vite emits the main entry in the head without custom attributes. In
    // development the source entry is in the body, after the root.
    const entry = document.querySelector(
      'head > script[type="module"][src^="/assets/main-"][src$=".js"], ' +
        'body > script[type="module"][src="/src/main.tsx"]',
    )
    if (event.target !== entry) return
    window.removeEventListener('error', startupFailed, true)
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', showStartupFailure, {
        once: true,
      })
    } else {
      showStartupFailure()
    }
  }

  window.addEventListener('error', startupFailed, true)
})()
