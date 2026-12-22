import { describe, expect, it } from 'vitest'
import { registry } from '../../src/modules/registry'

describe('registry', () => {
  it('registers all fifteen modules this build ships, in the order they are declared', () => {
    expect(registry.ids).toEqual([
      'fullscreen',
      'direction',
      'motion',
      'regroup',
      'readouts',
      'prefetch',
      'annotations',
      'settings',
      'credits',
      'zoom',
      'fit',
      'help',
      'layout',
      'borrow',
      'page-match',
    ])
  })

  it('every module has a non-empty label, for the settings panel section heading', () => {
    for (const mod of registry.all()) {
      expect(mod.label.length).toBeGreaterThan(0)
    }
  })
})
