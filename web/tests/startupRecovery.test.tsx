/// <reference types="vitest/jsdom" />
import { expect, it, onTestFinished, vi } from 'vitest'
import indexHtml from '../index.html?raw'
import themeJs from '../public/theme.js?raw'

function runEarlyScript() {
  const listeners = vi.spyOn(window, 'addEventListener')
  new Function('window', 'document', 'localStorage', themeJs)(
    window,
    document,
    localStorage,
  )
  for (const [type, listener, options] of listeners.mock.calls) {
    onTestFinished(() => window.removeEventListener(type, listener, options))
  }
  listeners.mockRestore()
}

it.each([
  ['before body', false],
  ['before root', true],
])('shows one Reload when the protected entry fails %s', (_, hasBody) => {
  const body = document.body
  if (!hasBody) body.remove()
  const ready = vi.spyOn(document, 'readyState', 'get')
  ready.mockReturnValue('loading')
  onTestFinished(() => {
    ready.mockRestore()
    body.replaceChildren()
    document.head.replaceChildren()
    document.documentElement.append(body)
  })
  runEarlyScript()
  document.head.innerHTML =
    '<script type="module" src="/assets/main-streaming.js"></script>'
  const entry = document.head.querySelector('script')!
  entry.dispatchEvent(new Event('error'))
  entry.dispatchEvent(new Event('error'))
  expect(document.querySelector('button')).toBeNull()

  body.innerHTML =
    '<div id="root" data-protected-document><main>Private shelf</main></div>'
  document.documentElement.append(body)
  ready.mockReturnValue('interactive')
  document.dispatchEvent(new Event('DOMContentLoaded'))

  const root = document.querySelector<HTMLElement>('#root')!
  const buttons = document.querySelectorAll('button')
  expect(buttons).toHaveLength(1)
  expect(buttons[0].textContent).toBe('Reload')
  expect(buttons[0].closest('#root')).toBeNull()
  expect(root.hidden).toBe(true)
  expect(root.hasAttribute('data-protected-document')).toBe(true)
})

it('reloads the current page after the source index entry fails', () => {
  const initialUrl = window.location.href
  const url = '/?library=7#shelf'
  window.history.replaceState(null, '', url)
  const navigation = vi.fn(() => window.location.href)
  jsdom.virtualConsole.on('jsdomError', navigation)
  onTestFinished(() => {
    jsdom.virtualConsole.off('jsdomError', navigation)
    window.history.replaceState(null, '', initialUrl)
    document.head.replaceChildren()
    document.body.replaceChildren()
  })
  runEarlyScript()
  const index = new DOMParser().parseFromString(indexHtml, 'text/html')
  document.head.innerHTML = index.head.innerHTML
  document.body.innerHTML = index.body.innerHTML
  const entry = document.querySelector('script[type="module"]')!
  const late = document.createElement('script')
  late.type = 'module'
  late.src = '/assets/other.js'
  document.head.append(late)
  document.body.insertAdjacentHTML(
    'beforeend',
    '<img src="/cover/3"><script src="/other.js"></script>',
  )
  document.head.insertAdjacentHTML(
    'beforeend',
    '<link rel="modulepreload" href="/assets/shared.js">',
  )

  for (const failed of document.querySelectorAll(
    'img, script, link[rel="modulepreload"]',
  )) {
    if (failed !== entry) failed.dispatchEvent(new Event('error'))
  }
  window.dispatchEvent(new ErrorEvent('error'))
  expect(document.querySelector('button')).toBeNull()

  entry.dispatchEvent(new Event('error'))
  const buttons = document.querySelectorAll('button')
  expect(buttons).toHaveLength(1)
  expect(buttons[0].textContent).toBe('Reload')
  expect(navigation).not.toHaveBeenCalled()

  buttons[0].click()
  expect(navigation).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({
      message: 'Not implemented: navigation to another Document',
    }),
  )
  expect(navigation).toHaveReturnedWith(window.location.origin + url)
})
