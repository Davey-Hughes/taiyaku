import { describe, expect, it } from 'vitest'
import type { Derived, FinishedScan, Walk } from '../src/config'
import { ScanReport } from '../src/ScanReport'
import { mount } from './support/mount'

const walk = (over: Partial<Walk> = {}): Walk => ({
  root: '/srv/manga',
  dirs: 156,
  files: 1858,
  added: 3,
  updated: 0,
  gone: 0,
  refused: null,
  unreadable_dirs: [],
  excluded_dirs: [],
  excluded_files: 0,
  bad_exclude_patterns: [],
  forgotten_by_exclusion: 0,
  taken_over: 0,
  ...over,
})

const derived = (over: Partial<Derived> = {}): Derived => ({
  series: 130,
  works: 1858,
  editions: 1883,
  members: 1883,
  chapters_in_entries: 0,
  between_volumes: 0,
  chapters_by_pages: 0,
  chapters_by_hand: 0,
  chapters_by_name: 0,
  folded_series: [],
  split_series: [],
  titletree_thumbnails: 0,
  unreadable: {
    total: 0,
    refused_format: 0,
    by_format: {},
    uncounted: [],
    vanished: [],
    unmeasured: [],
    no_pages: 0,
  },
  suppressed: 0,
  rekeyed: 0,
  kept_editions: 0,
  emptied_works: 0,
  unfolded_works: 0,
  unfoldable: [],
  unreadable_hand: [],
  repaired_documents: 0,
  unwritable_documents: [],
  orphan_documents: [],
  declined_documents: [],
  stale_documents: [],
  moved_positions: 0,
  lost_positions: 0,
  moved_notes: 0,
  dropped_notes: 0,
  waiting_rows: 0,
  read_through: 0,
  moved_truth_pages: 0,
  moved_truth_collisions: 0,
  discarded_rows: 0,
  uncarried_alignments: 0,
  series_holding_no_work: 0,
  merged: 0,
  unrecognised_kinds: 0,
  raised: 0,
  root_removed_mid_derive: 0,
  marked_missing: 0,
  found_again: 0,
  joined: 0,
  followed: 0,
  unwritten_alignments: 0,
  moved_editions: 0,
  unmoved_editions: 0,
  spares: 0,
  copy_editions: 0,
  ranged: 0,
  issues: 0,
  retired_editions: 0,
  unretired_editions: 0,
  dropped_page_flags: 0,
  dropped_alignments: 0,
  kept_seed_rule: null,
  ...over,
})

const finished = (over: Partial<FinishedScan> = {}): FinishedScan => ({
  scan: walk(),
  derive: derived(),
  ...over,
})

describe('ScanReport', () => {
  it('heads the derive block as covering every library', () => {
    const host = mount(<ScanReport outcome={finished()} />)
    expect(
      host.querySelector('.derived h3, .derived h4, .derived h5')?.textContent,
    ).toBe('What derivation made of every library')
  })

  it('draws an empty unreadable list as zero rather than omitting it', () => {
    // C4 §3's whole discipline. "Nothing unreadable this time" and "this
    // field does not exist in this version" must not look the same, and a
    // missing row is how they stop looking different.
    const host = mount(<ScanReport outcome={finished()} />)
    const row = host.querySelector('[data-field="unreadable"]')
    expect(row).not.toBeNull()
    expect(row?.textContent).toContain('0')
  })

  it('draws every field of both reports', () => {
    // Seventy-one: twelve from the walk, fifty-four from the derive, and the
    // five causes drawn under `unreadable`. The derive's fifty-fifth,
    // `kept_seed_rule`, names a rule rather than counting, and is null here.
    // The walk's thirteenth, `taken_over`, is drawn only when it is not zero,
    // which it is not here.
    // Counted rather than spot-checked, because the failure this guards is a
    // field quietly dropped on the way out.
    const host = mount(<ScanReport outcome={finished()} />)
    expect(host.querySelectorAll('[data-field]')).toHaveLength(72)
    expect(
      Array.from(host.querySelectorAll('[data-field*="chapter"]'), (row) =>
        row.getAttribute('data-field'),
      ).sort(),
    ).toEqual([
      'chapters_by_hand',
      'chapters_by_name',
      'chapters_by_pages',
      'chapters_in_entries',
    ])
  })

  it('draws the chapter rows together: placed by their pages, placed by hand, joined by name, left in an entry, then between volumes', () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            chapters_by_pages: 2,
            chapters_by_hand: 4,
            chapters_by_name: 1,
            chapters_in_entries: 3,
            between_volumes: 5,
          }),
        })}
      />,
    )
    const rows = Array.from(
      host.querySelectorAll('.derived [data-field]'),
      (row) => [
        row.getAttribute('data-field'),
        row.querySelector('dt')?.textContent,
        row.querySelector('dd')?.textContent,
      ],
    )
    const first = rows.findIndex(([field]) => field === 'chapters_by_pages')
    expect(rows.slice(first, first + 5)).toEqual([
      ['chapters_by_pages', 'Chapters placed in a volume by their pages', '2'],
      ['chapters_by_hand', 'Chapters placed in a volume by hand', '4'],
      ['chapters_by_name', 'Chapters joined to their volume by name', '1'],
      [
        'chapters_in_entries',
        "Chapters left in their series' chapter entry",
        '3',
      ],
      ['between_volumes', 'Extras and ranges listed between volumes', '5'],
    ])
  })

  it("draws each chapter series read as its volumes' after the chapter rows", () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            folded_series: [
              'Bocchi the Rock → Bocchi the Rock! (72 chapters)',
              'Foo → Foo! (1 chapter)',
            ],
          }),
        })}
      />,
    )
    const row = host.querySelector('.derived [data-field="folded_series"]')
    expect(row?.querySelector('dt')?.textContent).toBe(
      "Chapter series read as their volumes' series",
    )
    expect(row?.querySelector('dd')?.textContent).toBe('2')
    expect(
      Array.from(row?.querySelectorAll('li') ?? [], (li) => li.textContent),
    ).toEqual([
      'Bocchi the Rock → Bocchi the Rock! (72 chapters)',
      'Foo → Foo! (1 chapter)',
    ])
    const fields = Array.from(
      host.querySelectorAll('.derived [data-field]'),
      (field) => field.getAttribute('data-field'),
    )
    expect(fields.indexOf('folded_series')).toBe(
      fields.indexOf('between_volumes') + 1,
    )
  })

  it('draws each title split into runs after the folded series', () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            split_series: [
              'Fantastic Four → Fantastic Four (2013), Fantastic Four (2014)',
              'X-Force → X-Force (2002), X-Force (2014)',
            ],
          }),
        })}
      />,
    )
    const row = host.querySelector('.derived [data-field="split_series"]')
    expect(row?.querySelector('dt')?.textContent).toBe('Titles split into runs')
    expect(row?.querySelector('dd')?.textContent).toBe('2')
    expect(row?.hasAttribute('data-zero')).toBe(false)
    expect(
      Array.from(row?.querySelectorAll('li') ?? [], (li) => li.textContent),
    ).toEqual([
      'Fantastic Four → Fantastic Four (2013), Fantastic Four (2014)',
      'X-Force → X-Force (2002), X-Force (2014)',
    ])
    const fields = Array.from(
      host.querySelectorAll('.derived [data-field]'),
      (field) => field.getAttribute('data-field'),
    )
    expect(fields.indexOf('split_series')).toBe(
      fields.indexOf('folded_series') + 1,
    )
  })

  it('draws no title split into runs as zero, with no list', () => {
    const host = mount(<ScanReport outcome={finished()} />)
    const row = host.querySelector('.derived [data-field="split_series"]')
    expect(row?.querySelector('dd')?.textContent).toBe('0')
    expect(row?.hasAttribute('data-zero')).toBe(true)
    expect(row?.querySelectorAll('li')).toHaveLength(0)
  })

  it.each<[keyof Derived, string, number]>([
    ['chapters_by_pages', 'Chapters placed in a volume by their pages', 2],
    ['chapters_by_hand', 'Chapters placed in a volume by hand', 4],
    ['chapters_by_name', 'Chapters joined to their volume by name', 1],
    ['chapters_in_entries', "Chapters left in their series' chapter entry", 3],
    ['between_volumes', 'Extras and ranges listed between volumes', 5],
    ['titletree_thumbnails', 'Cover thumbnail(s) left unread', 1],
    ['waiting_rows', 'Reading positions and notes left waiting', 5],
    ['read_through', 'Volumes counted as read', 7],
  ])(
    'draws %s with its own label, including at zero',
    (field, label, count) => {
      for (const n of [0, count]) {
        const host = mount(
          <ScanReport
            outcome={finished({ derive: derived({ [field]: n }) })}
          />,
        )
        const row = host.querySelector(`[data-field="${field}"]`)
        expect(row?.querySelector('dt')?.textContent).toBe(label)
        expect(row?.querySelector('dd')?.textContent).toBe(String(n))
        expect(row?.hasAttribute('data-zero')).toBe(n === 0)
      }
    },
  )

  it('draws Taken over beside Gone when the walk took rows over, and not at all when it took none', () => {
    const took = mount(
      <ScanReport outcome={finished({ scan: walk({ taken_over: 4 }) })} />,
    )
    const fields = [...took.querySelectorAll('.walk [data-field]')].map((el) =>
      el.getAttribute('data-field'),
    )
    expect(fields[fields.indexOf('gone') + 1]).toBe('taken_over')
    const row = took.querySelector('[data-field="taken_over"]')
    expect(row?.querySelector('dt')?.textContent).toBe('Taken over')
    expect(row?.querySelector('dd')?.textContent).toBe('4')
    expect(took.querySelectorAll('[data-field]')).toHaveLength(73)

    const none = mount(<ScanReport outcome={finished()} />)
    expect(none.querySelector('[data-field="taken_over"]')).toBeNull()
  })

  it('says why each unreadable entry was skipped, cause by cause', () => {
    // O90. Per element, with a different number in every cause, so a label
    // paired with another cause's count, or a path drawn under the other
    // list, fails here where a whole-page `toContain` would pass.
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            unreadable: {
              total: 32,
              refused_format: 15,
              by_format: { '7z': 3, rar: 12 },
              uncounted: ['/srv/manga/Bisque Doll/Bisque Doll.cbz'],
              vanished: ['/srv/manga/Gone - v01', '/srv/manga/Gone - v02'],
              unmeasured: [
                '/srv/manga/Shut - v01.cbz',
                '/srv/manga/Shut - v02.cbz',
                '/srv/manga/Shut - v03.cbz',
              ],
              no_pages: 11,
            },
          }),
        })}
      />,
    )
    const row = host.querySelector('[data-field="unreadable"]')
    // The non-zero side of the wrapper's own `data-zero`: `finished()`'s
    // default (used by the broad sweep below) covers `total: 0` only, so
    // this fixture is what proves the wrapper stays unmarked when its total
    // is not zero, not merely that it can be marked.
    expect(row?.hasAttribute('data-zero')).toBe(false)
    expect(row?.querySelector(':scope > dt')?.textContent).toBe('Unreadable')
    expect(row?.querySelector(':scope > dd')?.firstChild?.textContent).toBe(
      '32',
    )

    // Each cause is a row of its own, right under Unreadable in the same
    // list, and Unreadable's row holds its label and its total alone.
    expect(row?.querySelector('[data-field]')).toBeNull()
    expect(
      [...(row?.querySelectorAll(':scope > dd') ?? [])].map(
        (dd) => dd.textContent,
      ),
    ).toEqual(['32'])
    const under: (string | null)[] = []
    for (
      let next = row?.nextElementSibling;
      next?.classList.contains('cause');
      next = next.nextElementSibling
    ) {
      under.push(next.getAttribute('data-field'))
    }
    expect(under).toEqual([
      'unreadable.by_format',
      'unreadable.uncounted',
      'unreadable.vanished',
      'unreadable.unmeasured',
      'unreadable.no_pages',
    ])

    const formats = host.querySelector('[data-field="unreadable.by_format"]')
    expect(formats?.querySelector('dt')?.textContent).toBe(
      'In a format taiyaku does not read',
    )
    // The number alone in its own value, the list in the one after it.
    expect(
      [...(formats?.querySelectorAll(':scope > dd') ?? [])].map(
        (dd) => dd.querySelector('li') === null && dd.textContent,
      ),
    ).toEqual(['15', false])
    expect(
      [...(formats?.querySelectorAll('li') ?? [])].map((li) => [
        li.querySelector('code')?.textContent,
        li.textContent,
      ]),
    ).toEqual([
      ['7z', '7z 3'],
      ['rar', 'rar 12'],
    ])

    for (const [field, label, paths] of [
      [
        'unreadable.uncounted',
        'Pages could not be counted',
        ['/srv/manga/Bisque Doll/Bisque Doll.cbz'],
      ],
      [
        'unreadable.vanished',
        'Gone before they could be hashed or measured',
        ['/srv/manga/Gone - v01', '/srv/manga/Gone - v02'],
      ],
      [
        'unreadable.unmeasured',
        'Page height could not be measured',
        [
          '/srv/manga/Shut - v01.cbz',
          '/srv/manga/Shut - v02.cbz',
          '/srv/manga/Shut - v03.cbz',
        ],
      ],
    ] as const) {
      const cause = host.querySelector(`[data-field="${field}"]`)
      expect(cause, `${field} must be drawn`).not.toBeNull()
      expect(cause?.querySelector('dt')?.textContent).toBe(label)
      expect(cause?.querySelector('dd')?.textContent).toBe(String(paths.length))
      expect(
        [...(cause?.querySelectorAll('li code') ?? [])].map(
          (code) => code.textContent,
        ),
      ).toEqual(paths)
    }

    const noPages = host.querySelector('[data-field="unreadable.no_pages"]')
    expect(noPages?.querySelector('dt')?.textContent).toBe(
      'Holding no page images',
    )
    expect(noPages?.querySelector('dd')?.textContent).toBe('11')
  })

  it('draws every unreadable cause at zero rather than omitting it', () => {
    const host = mount(<ScanReport outcome={finished()} />)
    for (const field of [
      'unreadable.by_format',
      'unreadable.uncounted',
      'unreadable.vanished',
      'unreadable.unmeasured',
      'unreadable.no_pages',
    ]) {
      const cause = host.querySelector(`[data-field="${field}"]`)
      expect(cause, `${field} must be drawn`).not.toBeNull()
      expect(cause?.querySelector('dd')?.textContent).toBe('0')
    }
  })

  it('draws alignments a fold left behind apart from rows it discarded', () => {
    // O76: a fold carries an alignment, and the one it cannot carry is not a
    // discarded row. Per element, with a different number in each, so a label
    // paired with the other row's count fails.
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({ discarded_rows: 4, uncarried_alignments: 9 }),
        })}
      />,
    )
    for (const [field, label, n] of [
      ['discarded_rows', 'Rows discarded', '4'],
      ['uncarried_alignments', 'Alignments not carried', '9'],
    ]) {
      const row = host.querySelector(`[data-field="${field}"]`)
      expect(row, `${field} must be drawn`).not.toBeNull()
      expect(row?.querySelector('dt')?.textContent).toBe(label)
      expect(row?.querySelector('dd')?.textContent).toBe(n)
    }
  })

  it('draws identical notes dropped apart from notes moved', () => {
    // O78: a fold drops a note copy the surviving work already holds
    // identically, and that is not a move. Per element, with a different
    // number in each, so a label paired with the other row's count fails.
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({ moved_notes: 3, dropped_notes: 7 }),
        })}
      />,
    )
    for (const [field, label, n] of [
      ['moved_notes', 'Notes moved', '3'],
      ['dropped_notes', 'Identical notes dropped', '7'],
    ]) {
      const row = host.querySelector(`[data-field="${field}"]`)
      expect(row, `${field} must be drawn`).not.toBeNull()
      expect(row?.querySelector('dt')?.textContent).toBe(label)
      expect(row?.querySelector('dd')?.textContent).toBe(n)
    }
  })

  it('draws the rows left waiting, then the volumes counted read, right after the notes moved', () => {
    // Design §7: a row that cannot follow its chapter waits on its old work,
    // and a position past a volume's chapters counts that volume read. Each
    // field its own number, so a row drawing another's count, or a label
    // paired with another's row, fails.
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({ moved_notes: 3, waiting_rows: 5, read_through: 7 }),
        })}
      />,
    )
    const rows = ['waiting_rows', 'read_through'].map((field) => {
      const row = host.querySelector(`[data-field="${field}"]`)
      return [
        field,
        row?.querySelector('dt')?.textContent,
        row?.querySelector('dd')?.textContent,
      ]
    })
    expect(rows).toEqual([
      ['waiting_rows', 'Reading positions and notes left waiting', '5'],
      ['read_through', 'Volumes counted as read', '7'],
    ])
    const fields = [...host.querySelectorAll('.derived [data-field]')].map(
      (el) => el.getAttribute('data-field'),
    )
    const moved = fields.indexOf('moved_notes')
    expect(fields.slice(moved, moved + 3)).toEqual([
      'moved_notes',
      'waiting_rows',
      'read_through',
    ])
  })

  it('puts what the scan did not do before what it did', () => {
    const host = mount(<ScanReport outcome={finished()} />)
    const fields = [...host.querySelectorAll('[data-field]')].map((el) =>
      el.getAttribute('data-field'),
    )
    expect(fields.indexOf('unreadable')).toBeLessThan(fields.indexOf('works'))
    expect(fields.indexOf('suppressed')).toBeLessThan(fields.indexOf('series'))
  })

  it('puts what the walk did not do before what it did', () => {
    const host = mount(<ScanReport outcome={finished()} />)
    const fields = [...host.querySelectorAll('[data-field]')].map((el) =>
      el.getAttribute('data-field'),
    )

    // refused sits between the two groups and is neither, so it is left out
    // of both lists rather than forced onto one side.
    const didNotDo = [
      'unreadable_dirs',
      'excluded_dirs',
      'bad_exclude_patterns',
      'excluded_files',
      'forgotten_by_exclusion',
    ]
    const achievement = ['dirs', 'files', 'added', 'updated', 'gone']

    for (const before of didNotDo) {
      for (const after of achievement) {
        // `indexOf` answers -1 for a field this render dropped entirely, and
        // -1 < anything holds — so a confession row removed outright would
        // pass this same comparison. Both indices must actually be present
        // before their order means anything.
        expect(
          fields.indexOf(before),
          `${before} must be rendered`,
        ).toBeGreaterThanOrEqual(0)
        expect(
          fields.indexOf(after),
          `${after} must be rendered`,
        ).toBeGreaterThanOrEqual(0)
        expect(
          fields.indexOf(before),
          `${before} must precede ${after}`,
        ).toBeLessThan(fields.indexOf(after))
      }
    }
  })

  it('names an unreadable directory rather than a count alone', () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          scan: walk({ unreadable_dirs: ['/srv/manga/broken'] }),
        })}
      />,
    )
    expect(host.textContent).toContain('/srv/manga/broken')
  })

  it("draws spec B's refusal as a refusal, not as a count", () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          scan: walk({
            refused: 'the root held 1858 entries last scan and 0 now',
          }),
        })}
      />,
    )
    const refusal = host.querySelector('[role="alert"]')
    expect(refusal?.textContent).toContain('0 now')
  })

  it('names the work an orphaned document was absorbed into', () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            orphan_documents: [
              {
                path: '/srv/manga/.taiyaku/x.library.json',
                title: 'Monster',
                absorbed_into: { slug: 'monster-01', title: 'Monster v1' },
              },
            ],
          }),
        })}
      />,
    )
    expect(host.textContent).toContain('Monster v1')
  })

  it('draws a failed scan as the failure it is', () => {
    const host = mount(<ScanReport outcome={{ error: 'the scan panicked' }} />)
    expect(host.querySelector('[role="alert"]')?.textContent).toContain(
      'the scan panicked',
    )
    expect(host.querySelectorAll('[data-field]')).toHaveLength(0)
  })

  it('draws a cancelled scan as the step it stopped in, with no counts and no alert', () => {
    const host = mount(
      <ScanReport outcome={{ cancelled: { step: 'resolving' } }} />,
    )
    expect(
      [...host.querySelectorAll('.scan-report > p')].map((p) => [
        p.textContent,
        p.getAttribute('role'),
      ]),
    ).toEqual([['Cancelled while reading files', null]])
    expect(host.querySelectorAll('[data-field]')).toHaveLength(0)
  })

  it('lists a declined document, which is not an orphan', async () => {
    // A root that stopped keeping documents reports the file rather than
    // deleting it, and rather than calling it orphaned.
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            declined_documents: [
              { path: '/srv/manga/.taiyaku/y.library.json', title: 'Pluto' },
            ],
          }),
        })}
      />,
    )
    const row = host.querySelector('[data-field="declined_documents"]')
    expect(row?.textContent).toContain('/srv/manga/.taiyaku/y.library.json')
    expect(row?.textContent).toContain('Pluto')
  })

  it('draws an orphan that nothing absorbed, and one with no title', () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            orphan_documents: [
              {
                path: '/srv/manga/.taiyaku/z.library.json',
                title: null,
                absorbed_into: null,
              },
            ],
            declined_documents: [
              { path: '/srv/manga/.taiyaku/w.library.json', title: null },
            ],
          }),
        })}
      />,
    )
    expect(host.textContent).toContain('z.library.json')
    expect(host.textContent).not.toContain('absorbed into')
  })

  it('lists the paths behind every path-valued field, not just their counts', () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            unfoldable: ['a-fold'],
            unreadable_hand: ['bad.json'],
            unwritable_documents: ['readonly.json'],
            stale_documents: ['stale.json'],
          }),
        })}
      />,
    )
    for (const path of ['a-fold', 'bad.json', 'readonly.json', 'stale.json']) {
      expect(host.textContent).toContain(path)
    }
  })

  it('draws all four exclusion fields when nothing was excluded', () => {
    const host = mount(<ScanReport outcome={finished()} />)

    // Per element, never a whole-page toContain: a page-level match cannot
    // tell a zero beside the right label from one beside the wrong one.
    for (const [field, label] of [
      ['excluded_dirs', 'Directories excluded'],
      ['excluded_files', 'Files excluded'],
      ['forgotten_by_exclusion', 'Forgotten because excluded'],
      ['bad_exclude_patterns', 'Unusable exclude patterns'],
    ]) {
      const row = host.querySelector(`[data-field="${field}"]`)
      expect(row, `${field} must be drawn`).not.toBeNull()
      expect(row?.querySelector('dt')?.textContent).toBe(label)
      expect(row?.querySelector('dd')?.textContent).toContain('0')
    }
  })

  it('names what each directory field counts: directories walked, and members whose directory was removed mid-derive', () => {
    // Each label says what its field counts. `dirs` is every directory the
    // walk recorded, and `root_removed_mid_derive` counts members, not
    // directories: `write_roots` adds one for each member whose directory
    // was removed while the derive ran. Each label is read from its own
    // field's row, so a label cannot pass beside another field's count;
    // compared as one object so every wrong label is named at once.
    const host = mount(<ScanReport outcome={finished()} />)
    const fields = [
      'unreadable_dirs',
      'excluded_dirs',
      'dirs',
      'root',
      'root_removed_mid_derive',
    ]
    const labels = Object.fromEntries(
      fields.map((field) => [
        field,
        host.querySelector(`[data-field="${field}"] > dt`)?.textContent,
      ]),
    )

    expect(labels).toEqual({
      unreadable_dirs: 'Paths it could not read',
      excluded_dirs: 'Directories excluded',
      dirs: 'Directories walked',
      root: 'Directory',
      root_removed_mid_derive: 'Members whose directory was removed mid-derive',
    })
  })

  it('counts the works a derive marked missing among what it did not do, and those found again among what it did', () => {
    // O91. Each label is read from its own field's row, so swapping the two
    // labels fails; the zero is marked and the count beside it drawn.
    const host = mount(
      <ScanReport
        outcome={finished({ derive: derived({ found_again: 2 }) })}
      />,
    )
    const rows = ['marked_missing', 'found_again'].map((field) => {
      const row = host.querySelector(`[data-field="${field}"]`)
      return [
        field,
        row?.querySelector('dt')?.textContent,
        row?.querySelector('dd')?.textContent,
        row?.getAttribute('data-zero'),
      ]
    })
    expect(rows).toEqual([
      ['marked_missing', 'Works marked missing', '0', ''],
      ['found_again', 'Missing works found again', '2', null],
    ])
    const fields = [...host.querySelectorAll('.derived [data-field]')].map(
      (el) => el.getAttribute('data-field'),
    )
    // Against a row inside each group, not the boundary: the DOM marks no
    // boundary, so a row first among what it did sits where the last of what
    // it did not do would.
    expect(fields.indexOf('marked_missing')).toBeLessThan(
      fields.indexOf('declined_documents'),
    )
    expect(fields.indexOf('found_again')).toBeGreaterThan(
      fields.indexOf('series'),
    )
  })

  it('draws each count of a derive that joins volumes by content under its own label, on its own side', () => {
    // Each field its own number, so a row drawing another's count, or a
    // label paired with another's row, fails. The sides are read against a
    // row inside each group, as above, since the DOM marks no boundary.
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            unwritten_alignments: 3,
            unmoved_editions: 5,
            joined: 7,
            followed: 11,
            moved_editions: 13,
          }),
        })}
      />,
    )
    const rows = [
      'unwritten_alignments',
      'unmoved_editions',
      'joined',
      'followed',
      'moved_editions',
    ].map((field) => {
      const row = host.querySelector(`[data-field="${field}"]`)
      return [
        field,
        row?.querySelector('dt')?.textContent,
        row?.querySelector('dd')?.textContent,
      ]
    })
    expect(rows).toEqual([
      [
        'unwritten_alignments',
        'Alignments not written for volumes joined by content',
        '3',
      ],
      ['unmoved_editions', 'Editions whose move was refused', '5'],
      ['joined', 'Volumes joined by content', '7'],
      ['followed', 'Works moved with their directory', '11'],
      ['moved_editions', 'Editions moved to the work holding their file', '13'],
    ])
    const fields = [...host.querySelectorAll('.derived [data-field]')].map(
      (el) => el.getAttribute('data-field'),
    )
    const notDone = fields.indexOf('declined_documents')
    const done = fields.indexOf('series')
    expect(
      ['unwritten_alignments', 'unmoved_editions'].map(
        (field) => fields.indexOf(field) < notDone,
      ),
    ).toEqual([true, true])
    expect(
      ['joined', 'followed', 'moved_editions'].map(
        (field) => fields.indexOf(field) > done,
      ),
    ).toEqual([true, true, true])
  })

  it('draws each count of a derive’s copies under its own label, on its own side', () => {
    // Each field its own number, as above, so a row drawing another's count,
    // or a label paired with another's row, fails.
    const host = mount(
      <ScanReport
        outcome={finished({
          derive: derived({
            unretired_editions: 2,
            dropped_page_flags: 3,
            dropped_alignments: 17,
            spares: 5,
            copy_editions: 7,
            ranged: 11,
            issues: 906,
            retired_editions: 13,
          }),
        })}
      />,
    )
    const rows = [
      'unretired_editions',
      'dropped_page_flags',
      'dropped_alignments',
      'spares',
      'copy_editions',
      'ranged',
      'issues',
      'retired_editions',
    ].map((field) => {
      const row = host.querySelector(`[data-field="${field}"]`)
      return [
        field,
        row?.querySelector('dt')?.textContent,
        row?.querySelector('dd')?.textContent,
      ]
    })
    expect(rows).toEqual([
      [
        'unretired_editions',
        'Editions left standing though they hold a spare',
        '2',
      ],
      [
        'dropped_page_flags',
        'Page flags dropped with the copy they marked',
        '3',
      ],
      [
        'dropped_alignments',
        'Alignments dropped where no pair matches the copies shown',
        '17',
      ],
      ['spares', 'Spare copies', '5'],
      ['copy_editions', 'Copies shown as editions of their own', '7'],
      ['ranged', 'Books named by a range of volumes', '11'],
      ['issues', 'Comic issues', '906'],
      [
        'retired_editions',
        'Editions retired, each file a spare, shown elsewhere or gone',
        '13',
      ],
    ])
    const fields = [...host.querySelectorAll('.derived [data-field]')].map(
      (el) => el.getAttribute('data-field'),
    )
    const notDone = fields.indexOf('declined_documents')
    const done = fields.indexOf('series')
    expect(
      ['unretired_editions', 'dropped_page_flags', 'dropped_alignments'].map(
        (field) =>
          fields.indexOf(field) >= 0 && fields.indexOf(field) < notDone,
      ),
    ).toEqual([true, true, true])
    expect(
      ['spares', 'copy_editions', 'ranged', 'issues', 'retired_editions'].map(
        (field) => fields.indexOf(field) > done,
      ),
    ).toEqual([true, true, true, true, true])
  })

  it('marks a zero count and leaves a non-zero count unmarked', () => {
    // `finished()`'s default walk carries both: `added: 3` and `updated: 0`.
    // A fixture where every count is zero would prove only that the
    // attribute can be written (O92).
    const host = mount(<ScanReport outcome={finished()} />)
    const zero = host.querySelector('[data-field="updated"]')
    const value = host.querySelector('[data-field="added"]')
    expect(zero?.getAttribute('data-zero')).toBe('')
    expect(value?.hasAttribute('data-zero')).toBe(false)
  })

  it('marks an empty path list and leaves a populated one unmarked', () => {
    // `unfoldable` is overridden to one entry; `unreadable_hand` stays at
    // its default `[]`. Both are drawn through the shared `Paths`
    // component, so this exercises the same code the zero rows do.
    const host = mount(
      <ScanReport
        outcome={finished({ derive: derived({ unfoldable: ['a-fold'] }) })}
      />,
    )
    const zero = host.querySelector('[data-field="unreadable_hand"]')
    const value = host.querySelector('[data-field="unfoldable"]')
    expect(zero?.getAttribute('data-zero')).toBe('')
    expect(value?.hasAttribute('data-zero')).toBe(false)
  })

  it('marks the refused row as zero when nothing was refused, and unmarked when it was', () => {
    const notRefused = mount(<ScanReport outcome={finished()} />)
    expect(
      notRefused
        .querySelector('[data-field="refused"]')
        ?.getAttribute('data-zero'),
    ).toBe('')

    const refused = mount(
      <ScanReport
        outcome={finished({
          scan: walk({
            refused: 'the root held 1858 entries last scan and 0 now',
          }),
        })}
      />,
    )
    expect(
      refused
        .querySelector('[data-field="refused"]')
        ?.hasAttribute('data-zero'),
    ).toBe(false)
  })

  it('marks every row whose value is zero, whatever component drew it', () => {
    // Asserted over every `[data-field]` rather than per component, because a
    // row hand-rolled rather than routed through `Count`/`Paths` would keep
    // full strength beside its zero neighbours — the same fact drawn two
    // ways — and no per-component test would be looking at it.
    //
    // The first `<dd>`'s *first child node* is read, not the row's text: a
    // row of paths draws its list in a `<dd>` after the count's, and the
    // count alone is what a regex would have to find. The first child node
    // is the count alone in every component that draws one, so reading it
    // directly needs no regex.
    const host = mount(<ScanReport outcome={finished()} />)
    const wrong: string[] = []
    for (const row of host.querySelectorAll('[data-field]')) {
      const leading =
        row.querySelector('dd')?.firstChild?.textContent?.trim() ?? ''
      // Not a value row at all (e.g. `root`, whose `<dd>` holds a path) if
      // it is neither a bare number nor `no`/`yes`.
      const isNumber = /^\d+$/.test(leading)
      if (!isNumber && leading !== 'no' && leading !== 'yes') continue
      const isZero = leading === '0' || leading === 'no'
      const marked = row.hasAttribute('data-zero')
      if (isZero !== marked) {
        wrong.push(
          `${row.getAttribute('data-field')}: value ${leading}, marked ${marked}`,
        )
      }
    }
    expect(wrong).toEqual([])
  })

  it('names each excluded directory and each unusable pattern', () => {
    const host = mount(
      <ScanReport
        outcome={finished({
          scan: walk({
            excluded_dirs: ['Naruto/extras', 'Bleach/scans'],
            excluded_files: 12,
            forgotten_by_exclusion: 40,
            bad_exclude_patterns: ['`\\`: dangling'],
          }),
        })}
      />,
    )

    const dirs = host.querySelector('[data-field="excluded_dirs"]')
    expect(dirs?.querySelectorAll('li')).toHaveLength(2)
    expect(dirs?.textContent).toContain('Naruto/extras')
    expect(dirs?.textContent).toContain('Bleach/scans')

    expect(
      host.querySelector('[data-field="excluded_files"] dd')?.textContent,
    ).toBe('12')
    expect(
      host.querySelector('[data-field="forgotten_by_exclusion"] dd')
        ?.textContent,
    ).toBe('40')
    expect(
      host.querySelector('[data-field="bad_exclude_patterns"]')?.textContent,
    ).toContain('dangling')
  })

  // The whole line, so a change to any of its words fails. Position 2 and id
  // 1 differ, so a line that drew the id where the position goes fails.
  const KEPT_ON =
    'Rule 2, “series from my first directory”, is your own version of the seeded rule that took the series from the first directory under the root, so it is kept.'
  const kept = (enabled: boolean) =>
    derived({
      kept_seed_rule: {
        id: 1,
        position: 2,
        name: 'series from my first directory',
        enabled,
      },
    })

  it('names a kept rule 1 by its position and name over the derive’s counts, saying it is kept', () => {
    const host = mount(
      <ScanReport outcome={finished({ derive: kept(true) })} />,
    )
    const lines = [...host.querySelectorAll('.kept-seed')]
    expect(lines.map((line) => line.textContent)).toEqual([KEPT_ON])
    // In the derive's section, between its heading and its counts.
    expect(lines[0].parentElement?.classList.contains('derived')).toBe(true)
    expect(lines[0].previousElementSibling?.className).toBe('report-heading')
    expect(lines[0].nextElementSibling?.tagName).toBe('DL')
    // A sentence and not a row: the rows the report draws are the same.
    expect(host.querySelectorAll('[data-field]')).toHaveLength(72)
  })

  it('says a kept rule 1 that is off is off', () => {
    const host = mount(
      <ScanReport outcome={finished({ derive: kept(false) })} />,
    )
    expect(
      [...host.querySelectorAll('.kept-seed')].map((line) => line.textContent),
    ).toEqual([`${KEPT_ON} It is off.`])
  })

  it('draws no kept-rule line where the migration kept no rule 1', () => {
    const host = mount(<ScanReport outcome={finished()} />)
    expect(host.querySelectorAll('.kept-seed')).toHaveLength(0)
    expect(host.textContent).not.toContain('seeded rule')
  })
})
