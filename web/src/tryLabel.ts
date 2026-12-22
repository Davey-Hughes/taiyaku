/**
 * The name of the try server this build is for, or `''` for any other build.
 *
 * Several try servers are open at once, one per branch, and nothing else on
 * a screen says which branch drew it. The tab's title and the build's label
 * carry the name so that whoever is trying the branches can tell them apart.
 *
 * **Written out as `import.meta.env.VITE_TAIYAKU_TRY`**, which Vite replaces
 * in the browser's build and in the server renderer's alike, so both draw the
 * same label. Read on each call, so a test can stub it.
 */
export function tryLabel(): string {
  return import.meta.env.VITE_TAIYAKU_TRY ?? ''
}
