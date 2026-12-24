import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import { BrowserRouter } from 'react-router'
import './index.css'
import { syncDocumentPreferences } from './documentPreferences'
import { AppTree, hydrateDocument, takeDocumentStart } from './documentStart.ts'
import { preloadReaderForPath } from './routeChunks.ts'
import { stylesheetsSettled } from './stylesheets.ts'
import { applyTheme, loadTheme } from './theme.ts'

// Again here, after the pre-paint script `/theme.js` has done it: should that
// file fail to load, what it costs is a flash of the OS's theme, not the
// wrong theme for the whole session.
applyTheme(loadTheme(), document.documentElement)
syncDocumentPreferences()

const root = document.getElementById('root')!

function mountClient() {
  // Keep the router mounted across sign-in so the visitor lands at the URL
  // they arrived on.
  createRoot(root).render(
    <StrictMode>
      <BrowserRouter>
        <AppTree />
      </BrowserRouter>
    </StrictMode>,
  )
}

const start = takeDocumentStart()

function begin() {
  if (start !== undefined) {
    void hydrateDocument(root, start).catch(() => {
      root.replaceChildren()
      root.removeAttribute('data-protected-document')
      root.hidden = false
      mountClient()
    })
  } else {
    mountClient()
  }
}

// Fetch a directly opened reader's chunk beside the stylesheet and the session
// check.
preloadReaderForPath(window.location.pathname)

// A screen measures and places itself as it is drawn, and nothing does so again
// when the style lands: a vertical book drawn before it opens at its start
// (O983).
const styled = stylesheetsSettled()
if (styled === undefined) begin()
else void styled.then(begin)
