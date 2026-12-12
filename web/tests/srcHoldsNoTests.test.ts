import { readdirSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'

// The vitest projects look only in `tests/`, so a test file under `src/`
// would never run and nothing else would say so.
const SRC = fileURLToPath(new URL('../src', import.meta.url))

it('keeps every test file out of src', () => {
  const strays = readdirSync(SRC, { recursive: true, encoding: 'utf8' })
    .filter((name) => /\.test\.tsx?$/.test(name))
    .sort()
  expect(strays).toEqual([])
})
