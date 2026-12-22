import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

/** A shared contract from `docs/contracts/`, by its name without `.json`. */
export function loadContract<T>(name: string): T {
  const path = fileURLToPath(
    new URL(`../../../docs/contracts/${name}.json`, import.meta.url),
  )
  return JSON.parse(readFileSync(path, 'utf8')) as T
}
