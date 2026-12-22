import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { documentTitle } from '../src/title'

describe('documentTitle — O173', () => {
  it('puts the screen first and the app last', () => {
    expect(documentTitle('Library')).toBe('Library — taiyaku')
  })

  it('says the app alone while the screen’s name is not known', () => {
    expect(documentTitle(undefined)).toBe('taiyaku')
    expect(documentTitle('')).toBe('taiyaku')
  })
})

describe('documentTitle on a try server', () => {
  beforeEach(() => {
    vi.stubEnv('VITE_TAIYAKU_TRY', 'library-groups')
  })

  afterEach(() => {
    vi.unstubAllEnvs()
  })

  it('puts the server’s name before the screen’s', () => {
    expect(documentTitle('Library')).toBe('[library-groups] Library — taiyaku')
  })

  it('puts it before the app’s name while the screen’s is not known', () => {
    expect(documentTitle(undefined)).toBe('[library-groups] taiyaku')
  })
})
