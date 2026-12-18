/**
 * Runs `run` with `IS_REACT_ACT_ENVIRONMENT` set to `false` so updates outside
 * `act` do not trigger React's act-environment warnings, then restores the
 * previous flag so nested calls keep `false` until the outermost call finishes.
 */
export async function withoutAct<T>(run: () => T | Promise<T>): Promise<T> {
  const was = globalThis.IS_REACT_ACT_ENVIRONMENT
  globalThis.IS_REACT_ACT_ENVIRONMENT = false
  try {
    return await run()
  } finally {
    globalThis.IS_REACT_ACT_ENVIRONMENT = was
  }
}
