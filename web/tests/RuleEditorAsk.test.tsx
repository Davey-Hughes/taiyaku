import { act } from 'react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import * as config from '../src/config'
import * as curation from '../src/curation'
import * as derive from '../src/libraries'
import { RuleEditor } from '../src/RuleEditor'
import { askRuleEditor, clearRuleAsk, peekRuleAsk } from '../src/ruleAsk'
import * as rulesApi from '../src/rules'
import type { Rule } from '../src/rules'
import { mount } from './support/mount'

// `RuleEditor.test.tsx`'s mocks, for the one thing this file asks: what the
// editor opens with when another screen asked it to.
vi.mock('../src/rules', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/rules')>()),
  listRules: vi.fn(),
  previewRules: vi.fn(),
  saveRules: vi.fn(),
  importRules: vi.fn(),
}))
vi.mock('../src/config', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/config')>()),
  listRoots: vi.fn(),
}))
vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(),
}))
vi.mock('../src/libraries', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/libraries')>()),
  deriveStatus: vi.fn(),
}))

const stored = (id: number, pattern: string): Rule => ({
  id,
  ordinal: id,
  enabled: true,
  root_id: null,
  kind: 'regex',
  pattern,
  match_on: 'path',
  set_series: 'Series',
  set_edition_key: null,
  set_kind: null,
  set_language: null,
  note: null,
  kept_seed: false,
})

const RAW: config.Root = {
  id: 3,
  path: '/lib/Raw',
  edition_key: null,
  default_kind: null,
  default_language: null,
  exclude_globs: null,
  scan_interval_secs: null,
  keeps_documents: false,
  last_scan_at: null,
} as config.Root

async function render() {
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(<RuleEditor />)
    await Promise.resolve()
    await Promise.resolve()
    await Promise.resolve()
  })
  if (!host) throw new Error('nothing mounted')
  return host
}

/** The open rule's form, as its fields read. */
const form = (host: HTMLElement) => {
  const field = (name: string) =>
    host.querySelector<HTMLInputElement | HTMLSelectElement>(
      `.rule-form [name="${name}"]`,
    )?.value
  return {
    kind: field('kind'),
    match_on: field('match_on'),
    pattern: field('pattern'),
    set_series: field('set_series'),
    set_edition_key: field('set_edition_key'),
    root_id: field('root_id'),
  }
}

beforeEach(() => {
  vi.clearAllMocks()
  clearRuleAsk(peekRuleAsk())
  vi.mocked(rulesApi.listRules).mockResolvedValue({
    rules: [stored(1, 'Manga/.*'), stored(2, 'Colour/.*')],
    complaints: [],
  })
  vi.mocked(config.listRoots).mockResolvedValue({ roots: [RAW] })
  vi.mocked(curation.listProposals).mockResolvedValue({
    proposals: [],
    counts: {},
  })
  vi.mocked(rulesApi.previewRules).mockResolvedValue({
    impact: {
      series_before: 1,
      series_after: 1,
      series_merged: 0,
      works_rehomed: 0,
      works_orphaned: 0,
      proposals_reopened: 0,
      proposals_raised: 0,
    },
    rows: [],
    rows_truncated: false,
    overrides: [],
  })
  vi.mocked(derive.deriveStatus).mockResolvedValue({
    derive_running: false,
    job_held: false,
  })
})

describe('RuleEditor: what another screen asked for', () => {
  it('opens a rule it was asked to fill in, unsaved, after the stored ones', async () => {
    askRuleEditor({
      draft: {
        root_id: 3,
        kind: 'prefix',
        pattern: 'Monster - Kanzenban/',
        match_on: 'path',
        set_edition_key: 'ja-kanzenban',
      },
    })
    const host = await render()

    expect(host.querySelectorAll('.rule-row')).toHaveLength(3)
    expect(form(host)).toEqual({
      kind: 'prefix',
      match_on: 'path',
      pattern: 'Monster - Kanzenban/',
      set_series: '',
      set_edition_key: 'ja-kanzenban',
      root_id: '3',
    })
    const sent = vi.mocked(rulesApi.previewRules).mock.calls.at(-1)?.[0]
    expect(sent?.at(-1)).toMatchObject({
      id: 0,
      ordinal: 3,
      pattern: 'Monster - Kanzenban/',
    })
  })

  it('opens a stored rule it was asked to open', async () => {
    askRuleEditor({ open: 2 })
    const host = await render()

    expect(host.querySelectorAll('.rule-row')).toHaveLength(2)
    expect(form(host).pattern).toBe('Colour/.*')
    expect(host.querySelector('[role="alert"]')).toBeNull()
  })

  it('says that a rule it was asked to open is gone, until another is opened', async () => {
    askRuleEditor({ open: 9 })
    const host = await render()
    const alerts = () =>
      [...host.querySelectorAll('[role="alert"]')].map((p) => p.textContent)
    expect(host.querySelector('.rule-form')).toBeNull()
    expect(alerts()).toEqual([
      'The rule you came to open is not here now: it has been deleted, or replaced by an import.',
    ])

    await act(async () => {
      host.querySelector<HTMLButtonElement>('.rule-row button.select')?.click()
    })
    expect(form(host).pattern).toBe('Manga/.*')
    expect(alerts()).toEqual([])

    const remove = [
      ...host.querySelectorAll<HTMLButtonElement>('.rule-row button'),
    ].find((button) => button.textContent === 'Delete')
    await act(async () => remove?.click())
    expect(host.querySelectorAll('.rule-row')).toHaveLength(1)
    expect(host.querySelector('.rule-form')).toBeNull()
    expect(alerts(), 'the rule deleted is not the one asked for').toEqual([])
  })

  it('takes an ask once, so the next visit opens as the rules stand', async () => {
    askRuleEditor({ draft: { pattern: 'Monster - Kanzenban/' } })
    await render()
    expect(peekRuleAsk()).toBeUndefined()

    const again = await render()
    expect(again.querySelectorAll('.rule-row')).toHaveLength(2)
    expect(again.querySelector('.rule-form')).toBeNull()
    expect(again.querySelector('[role="alert"]')).toBeNull()
  })
})
