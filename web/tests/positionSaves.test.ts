import { describe, expect, it } from 'vitest'
import {
  classifyRefusal,
  forgetPositionSaves,
  type KnownPosition,
  PositionSaveSession,
  randomSaveId,
} from '../src/positionSaves'

interface PositionStub {
  edition: string
  slot: number
  save?: string
  end?: { kind: string }
}

const pos = (
  edition: string,
  slot: number,
  save?: string,
  end?: { kind: string },
): PositionStub => ({
  edition,
  slot,
  ...(save !== undefined && { save }),
  ...(end !== undefined && { end }),
})

describe('randomSaveId', () => {
  it('generates valid 1-64 char URL-safe ids that do not repeat across calls', () => {
    const seen = new Set<string>()
    for (let i = 0; i < 100; i += 1) {
      const id = randomSaveId()
      expect(id).toMatch(/^[A-Za-z0-9_-]{1,64}$/)
      seen.add(id)
    }
    expect(seen.size).toBe(100)
  })
})

describe('classifyRefusal edge cases', () => {
  it('treats an empty edition array in knew as nothing cleared', () => {
    expect(
      classifyRefusal({
        answer: [
          { edition: 'raw', save: 'r2', finished: false, onScreen: false },
        ],
        save: { edition: 'en', id: 'p1', knew: { en: [], raw: ['r2'] } },
        laterOwn: [],
        unconfirmedOwn: {},
        openReader: false,
        isNewest: true,
      }),
    ).toEqual({ kind: 'resend', dropEditions: [] })
  })

  it('offers an unknown finish in another edition even if a known position is on screen', () => {
    expect(
      classifyRefusal({
        answer: [
          { edition: 'raw', save: 'r2', finished: true, onScreen: false },
          { edition: 'en', save: 'w1', finished: false, onScreen: true },
        ],
        save: { edition: 'en', id: 'p1', knew: { en: ['w1'] } },
        laterOwn: [],
        unconfirmedOwn: {},
        openReader: true,
        isNewest: true,
      }),
    ).toEqual({ kind: 'offer', edition: 'raw', save: 'r2' })
  })

  it('drops when all gone ids are unconfirmed own but save is no longer newest', () => {
    expect(
      classifyRefusal({
        answer: [],
        save: { edition: 'en', id: 'p2', knew: { en: ['p1'] } },
        laterOwn: [],
        unconfirmedOwn: { en: ['p1'] },
        openReader: false,
        isNewest: false,
      }),
    ).toEqual({ kind: 'drop' })
  })

  it('drops when a cleared edition has non-unconfirmed ids and openReader is false', () => {
    expect(
      classifyRefusal({
        answer: [
          { edition: 'raw', save: 'r2', finished: false, onScreen: false },
        ],
        save: {
          edition: 'en',
          id: 'p2',
          knew: { en: ['w1', 'p1'], raw: ['r2'] },
        },
        laterOwn: [],
        unconfirmedOwn: { en: ['p1'] },
        openReader: false,
        isNewest: true,
      }),
    ).toEqual({ kind: 'drop' })
  })

  it('treats a position carrying save.id as known', () => {
    expect(
      classifyRefusal({
        answer: [
          { edition: 'en', save: 'p1', finished: false, onScreen: false },
        ],
        save: { edition: 'en', id: 'p1', knew: {} },
        laterOwn: [],
        unconfirmedOwn: {},
        openReader: true,
        isNewest: true,
      }),
    ).toEqual({ kind: 'resend', dropEditions: [] })
  })

  it('ignores when a later own save appears in answer behind a newer position in another edition', () => {
    expect(
      classifyRefusal({
        answer: [
          { edition: 'en', save: 'w2', finished: false, onScreen: false },
          { edition: 'raw', save: 'p2', finished: false, onScreen: false },
        ],
        save: { edition: 'en', id: 'p1', knew: { en: ['w1'] } },
        laterOwn: ['p2'],
        unconfirmedOwn: {},
        openReader: true,
        isNewest: false,
      }),
    ).toEqual({ kind: 'ignore' })
  })

  it('accepts KnownPosition shape at type level', () => {
    const known: KnownPosition = { edition: 'en', save: 'w1', finished: false }
    expect(known.edition).toBe('en')
  })
})

describe('PositionSaveSession seeding and old-server mode', () => {
  it('atIndex 0 records index 0 and all older positions', () => {
    const session = new PositionSaveSession()
    session.seed(
      [pos('en', 10, 'w1'), pos('raw', 4, 'r1'), pos('fr', 2, 'f1')],
      { kind: 'atIndex', index: 0 },
    )
    const saved = session.beginSave('en')
    expect(saved.wire.save).toMatch(/^[A-Za-z0-9_-]{1,64}$/)
    expect(saved.wire.knew).toEqual({
      en: ['w1'],
      raw: ['r1'],
      fr: ['f1'],
    })
  })

  it('atIndex past 0 leaves newer positions unknown', () => {
    const session = new PositionSaveSession()
    session.seed(
      [pos('raw', 9, 'r2'), pos('en', 5, 'w1'), pos('fr', 1, 'f1')],
      { kind: 'atIndex', index: 1 },
    )
    const saved = session.beginSave('en')
    expect(saved.wire.knew).toEqual({
      en: ['w1'],
      fr: ['f1'],
    })
  })

  it('atIndex clamps negative index to 0 so all positions remain known', () => {
    const session = new PositionSaveSession()
    session.seed([pos('raw', 9, 'r2'), pos('en', 5, 'w1')], {
      kind: 'atIndex',
      index: -1,
    })
    expect(session.beginSave('en').wire.knew).toEqual({
      raw: ['r2'],
      en: ['w1'],
    })
  })

  it('atIndex also knows a newer position that is on screen', () => {
    const positions = [pos('raw', 2, 'r1'), pos('en', 2, 'w1')]
    const session = new PositionSaveSession()
    session.seed(positions, {
      kind: 'atIndex',
      index: 1,
      isOnScreen: (p) => p.edition === 'raw',
    })
    expect(session.beginSave('en').wire.knew).toEqual({
      raw: ['r1'],
      en: ['w1'],
    })

    const offScreen = new PositionSaveSession()
    offScreen.seed(positions, {
      kind: 'atIndex',
      index: 1,
      isOnScreen: () => false,
    })
    expect(offScreen.beginSave('en').wire.knew).toEqual({ en: ['w1'] })
  })

  it('onScreenOnly records only positions currently on screen', () => {
    const session = new PositionSaveSession()
    session.seed([pos('raw', 9, 'r2'), pos('en', 5, 'w1')], {
      kind: 'onScreenOnly',
      isOnScreen: (p) => p.edition === 'en' && p.slot === 5,
    })
    expect(session.beginSave('en').wire.knew).toEqual({ en: ['w1'] })

    const noneOnScreen = new PositionSaveSession()
    noneOnScreen.seed([pos('en', 5, 'w1')], {
      kind: 'onScreenOnly',
      isOnScreen: () => false,
    })
    expect(noneOnScreen.beginSave('en').wire.knew).toEqual({})
  })

  it('none records empty knew', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 5, 'w1')], { kind: 'none' })
    expect(session.beginSave('en').wire.knew).toEqual({})
  })

  it('enters old-server mode and omits wire.knew if any position lacks save', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 5), pos('raw', 4, 'r1')], {
      kind: 'atIndex',
      index: 0,
    })
    const first = session.beginSave('en')
    expect(first.wire.save).toMatch(/^[A-Za-z0-9_-]{1,64}$/)
    expect(first.wire.knew).toBeUndefined()
    expect('knew' in first.wire).toBe(false)

    const retry = session.beginSave('en', { isRetry: true })
    expect(retry.wire.knew).toBeUndefined()
    expect('knew' in retry.wire).toBe(false)
  })
})

describe('PositionSaveSession beginSave, cap eviction, and finishes', () => {
  it('includes earlier in-flight unconfirmed own saves in subsequent knew', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const p1 = session.beginSave('en')
    const p2 = session.beginSave('en')
    expect(p1.wire.knew).toEqual({ en: ['w1'] })
    expect(p2.wire.knew).toEqual({ en: ['w1', p1.id] })
  })

  it('drops oldest unconfirmed own ids first past 64 while keeping confirmed and newest', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1'), pos('raw', 2, 'r1')], {
      kind: 'atIndex',
      index: 0,
    })
    const sent: string[] = []
    for (let i = 0; i < 65; i += 1) {
      sent.push(session.beginSave('en').id)
    }
    const p66 = session.beginSave('en')
    const knew = p66.wire.knew!
    const allIds = Object.values(knew).flat()
    expect(allIds).toHaveLength(64)
    expect(knew.raw).toEqual(['r1'])
    expect(knew.en).toContain('w1')
    expect(knew.en).not.toContain(sent[0])
    expect(knew.en).not.toContain(sent[1])
    expect(knew.en).not.toContain(sent[2])
    expect(knew.en).toContain(sent[3])
    expect(knew.en).toContain(sent[64])
  })

  it('drops all unconfirmed ids when confirmed ids already fill the 64 cap', () => {
    const session = new PositionSaveSession()
    const positions = Array.from({ length: 64 }, (_, i) =>
      pos(`ed${i}`, i, `c${i}`),
    )
    session.seed(positions, { kind: 'atIndex', index: 0 })
    session.beginSave('ed0')
    const next = session.beginSave('ed0')
    const allIds = Object.values(next.wire.knew!).flat()
    expect(allIds).toHaveLength(64)
    expect(next.wire.knew?.ed0).toEqual(['c0'])
  })

  it('omits wire.knew on first finish send while keeping turnKnew, and includes wire.knew on retry', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })

    const first = session.beginSave('en', { isFinish: true })
    expect(first.wire.knew).toBeUndefined()
    expect('knew' in first.wire).toBe(false)
    expect(first.turnKnew).toEqual({ en: ['w1'] })

    const retry = session.beginSave('en', {
      isFinish: true,
      isRetry: true,
      reuseId: first.id,
    })
    expect(retry.id).toBe(first.id)
    expect(retry.wire.save).toBe(first.id)
    expect(retry.wire.knew).toEqual({ en: ['w1'] })
  })

  it('excludes own reused id from wire.knew when retrying a finish after network error', () => {
    const session = new PositionSaveSession()
    session.seed([], { kind: 'none' })
    const finish = session.beginSave('en', { isFinish: true })
    session.onError(finish)

    const retry = session.beginSave('en', {
      isFinish: true,
      isRetry: true,
      reuseId: finish.id,
    })
    expect(retry.id).toBe(finish.id)
    expect(retry.wire.knew).toEqual({})
  })

  it('classifies a 409 on a first finish send using turnKnew', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const finish = session.beginSave('en', { isFinish: true })

    // If finish used wire.knew ({}), w1 would be offered; using turnKnew it recognises overtaken.
    const answer = [pos('en', 1, 'w1')]
    expect(session.onConflict(finish, answer, () => false)).toEqual({
      kind: 'resend',
      isRetry: true,
    })
  })
})

describe('PositionSaveSession onSaved, onError, onConflict, and markOfferDrawn', () => {
  it('onSaved replaces confirmed id for that edition and retains only later in-flight saves', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1'), pos('raw', 1, 'r1')], {
      kind: 'atIndex',
      index: 0,
    })
    const p1 = session.beginSave('en')
    const p2 = session.beginSave('en')
    const p3 = session.beginSave('en')

    session.onSaved(p2)
    const p4 = session.beginSave('en')
    expect(p4.wire.knew).toEqual({
      raw: ['r1'],
      en: [p2.id, p3.id],
    })

    // Late out-of-order 204 for p1 must not revert confirmed back to p1.id.
    session.onSaved(p1)
    const p5 = session.beginSave('en')
    expect(p5.wire.knew?.en).toEqual([p2.id, p3.id, p4.id])

    // Fresh session with no seed records confirmed id on first 204.
    const unseeded = new PositionSaveSession()
    unseeded.seed([], { kind: 'none' })
    const u1 = unseeded.beginSave('en')
    unseeded.onSaved(u1)
    expect(unseeded.beginSave('en').wire.knew).toEqual({ en: [u1.id] })
  })

  it('onError keeps id in unconfirmed so next save lists it and 409 empty resends', () => {
    const session = new PositionSaveSession()
    session.seed([], { kind: 'none' })
    const p1 = session.beginSave('en')
    session.onError(p1)

    const p2 = session.beginSave('en')
    expect(p2.wire.knew).toEqual({ en: [p1.id] })

    const conflict = session.onConflict(p2, [], () => false)
    expect(conflict).toEqual({ kind: 'resend', isRetry: true })

    // After resend drops cleared edition 'en' and refused p2.id, retry sends {}.
    const p3 = session.beginSave('en', { isRetry: true })
    expect(p3.wire.knew).toEqual({})
  })

  it('removes refused save id from unconfirmed on 409 so overtake retry does not fail on empty answer', () => {
    const session = new PositionSaveSession()
    session.seed([], { kind: 'none' })
    const p1 = session.beginSave('en')
    expect(session.onConflict(p1, [], () => false)).toEqual({
      kind: 'resend',
      isRetry: true,
    })
    const retry = session.beginSave('en', { isRetry: true })
    expect(retry.wire.knew).toEqual({})
  })

  it('onConflict ignore recognises later own save even after that save landed', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const p1 = session.beginSave('en')
    const p2 = session.beginSave('en')
    session.onSaved(p2)

    expect(session.onConflict(p1, [pos('en', 2, p2.id)], () => false)).toEqual({
      kind: 'ignore',
    })
  })

  it('onConflict acceptOnScreen marks on-screen position known', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const p1 = session.beginSave('en')
    const w2 = pos('en', 2, 'w2')
    expect(session.onConflict(p1, [w2], (p) => p === w2)).toEqual({
      kind: 'acceptOnScreen',
      position: w2,
    })
    expect(session.beginSave('en').wire.knew).toEqual({ en: ['w2'] })
  })

  it('onConflict offer does not add the offered id to knew before markOfferDrawn', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1'), pos('fr', 1, 'f1')], {
      kind: 'atIndex',
      index: 0,
    })
    const p1 = session.beginSave('en')
    const r2 = pos('raw', 4, 'r2', { kind: 'comic' })
    const w2 = pos('en', 3, 'w2')
    const answer = [r2, w2]

    expect(session.onConflict(p1, answer, () => false)).toEqual({
      kind: 'offer',
      offered: r2,
      answer,
    })
    expect(session.beginSave('en').wire.knew).toEqual({
      en: ['w1'],
      fr: ['f1'],
    })
  })

  it('markOfferDrawn records offered and older positions while leaving newer ones unknown', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1'), pos('fr', 1, 'f1')], {
      kind: 'atIndex',
      index: 0,
    })
    const q1 = session.beginSave('en')
    const newerRaw = pos('raw', 8, 'r3')
    const drawnEn = pos('en', 9, 'w3')
    const olderFr = pos('fr', 2, 'f2')
    const answer = [newerRaw, drawnEn, olderFr]

    expect(session.onConflict(q1, answer, () => false)).toEqual({
      kind: 'offer',
      offered: newerRaw,
      answer,
    })
    session.markOfferDrawn(drawnEn, answer, 'en')
    expect(session.beginSave('en').wire.knew).toEqual({
      en: ['w3'],
      fr: ['f2'],
    })
  })

  it('markOfferDrawn clears stale ids of refusedEdition when absent from answer', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const errored = session.beginSave('en')
    session.onError(errored)
    const turned = session.beginSave('en')
    const finishRaw = pos('raw', 5, 'r9', { kind: 'comic' })

    expect(session.onConflict(turned, [finishRaw], () => false)).toEqual({
      kind: 'offer',
      offered: finishRaw,
      answer: [finishRaw],
    })
    session.markOfferDrawn(finishRaw, [finishRaw], 'en')
    expect(session.beginSave('en').wire.knew).toEqual({ raw: ['r9'] })
  })

  it('markOfferDrawn matches by edition+save copy and does not overwrite a newer 204', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const p1 = session.beginSave('en')
    const w2 = pos('en', 2, 'w2')
    session.onConflict(p1, [w2], () => false)

    const p2 = session.beginSave('en')
    session.onSaved(p2)

    session.markOfferDrawn({ ...w2 }, [w2], 'en')
    expect(session.beginSave('en').wire.knew).toEqual({ en: [p2.id] })
  })

  it('markOfferDrawn does not clear a newer 204 in refusedEdition when refusedEdition is absent from answer', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const p1 = session.beginSave('en')
    const finishRaw = pos('raw', 5, 'r9', { kind: 'comic' })
    session.onConflict(p1, [finishRaw], () => false)

    const p2 = session.beginSave('en', { isFinish: true })
    session.onSaved(p2)

    session.markOfferDrawn(finishRaw, [finishRaw], 'en')
    expect(session.beginSave('en').wire.knew).toEqual({
      en: [p2.id],
      raw: ['r9'],
    })
  })

  it('onConflict returns drop when overtaken and a newer save was already begun', () => {
    const session = new PositionSaveSession()
    session.seed([pos('raw', 2, 'r2'), pos('en', 1, 'w1')], {
      kind: 'atIndex',
      index: 0,
    })
    const p1 = session.beginSave('en')
    session.beginSave('en')
    expect(
      session.onConflict(
        p1,
        [pos('raw', 2, 'r2'), pos('en', 1, 'w1')],
        () => false,
      ),
    ).toEqual({ kind: 'drop' })
  })
})

describe('PositionSaveSession dispose and forgetPositionSaves', () => {
  it('dispose marks session inactive and makes late callbacks no-op', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const p1 = session.beginSave('en')
    expect(session.active).toBe(true)

    session.dispose()
    expect(session.active).toBe(false)
    session.beginSave('en')
    expect(session.beginSave('en').wire.knew).toEqual({ en: ['w1', p1.id] })
    expect(session.onConflict(p1, [pos('en', 2, 'w2')], () => false)).toEqual({
      kind: 'ignore',
    })
    session.onSaved(p1)
    session.onError(p1)
    session.markOfferDrawn(pos('en', 2, 'w2'), [pos('en', 2, 'w2')], 'en')
    expect(session.beginSave('en').wire.knew).toEqual({ en: ['w1', p1.id] })
  })

  it('forgetPositionSaves invalidates existing sessions while leaving newer sessions active', () => {
    const before = new PositionSaveSession()
    before.seed([pos('en', 1, 'w1')], { kind: 'atIndex', index: 0 })
    const p1 = before.beginSave('en')
    expect(before.active).toBe(true)

    forgetPositionSaves()
    expect(before.active).toBe(false)
    expect(before.onConflict(p1, [pos('en', 2, 'w2')], () => false)).toEqual({
      kind: 'ignore',
    })
    before.onSaved(p1)
    before.markOfferDrawn(pos('en', 2, 'w2'), [pos('en', 2, 'w2')], 'en')
    expect(before.beginSave('en').wire.knew).toEqual({ en: ['w1', p1.id] })

    const after = new PositionSaveSession()
    expect(after.active).toBe(true)
    expect(after.onConflict(p1, [pos('en', 2, 'w2')], () => false)).toEqual({
      kind: 'ignore',
    })
  })
})

describe('PositionSaveSession clear tracking (knew_clear)', () => {
  it('seeds cleared even when shown is none and attaches knew_clear on turns and first finish send', () => {
    const session = new PositionSaveSession()
    session.seed([], { kind: 'none' }, 'c1')

    const turn = session.beginSave('en')
    expect(turn.turnKnewClear).toBe('c1')
    expect(turn.wire).toEqual({
      save: turn.id,
      knew: {},
      knew_clear: 'c1',
    })

    const finish = session.beginSave('en', { isFinish: true })
    expect(finish.turnKnewClear).toBe('c1')
    expect('knew' in finish.wire).toBe(false)
    expect(finish.wire).toEqual({
      save: finish.id,
      knew_clear: 'c1',
    })

    const retry = session.beginSave('en', {
      isFinish: true,
      isRetry: true,
      reuseId: finish.id,
    })
    expect(retry.wire).toEqual({
      save: finish.id,
      knew: { en: [turn.id] },
      knew_clear: 'c1',
    })
  })

  it('sends explicit knew_clear: null when never cleared, and omits knew_clear on old servers', () => {
    const modern = new PositionSaveSession()
    modern.seed([], { kind: 'none' })
    const turn = modern.beginSave('en')
    expect(turn.turnKnewClear).toBeNull()
    expect('knew_clear' in turn.wire).toBe(true)
    expect(turn.wire.knew_clear).toBeNull()

    const finish = modern.beginSave('en', { isFinish: true })
    expect('knew' in finish.wire).toBe(false)
    expect('knew_clear' in finish.wire).toBe(true)
    expect(finish.wire.knew_clear).toBeNull()

    const legacy = new PositionSaveSession()
    legacy.seed([pos('en', 1)], { kind: 'atIndex', index: 0 }, 'c1')
    const legacyTurn = legacy.beginSave('en')
    expect('knew' in legacyTurn.wire).toBe(false)
    expect('knew_clear' in legacyTurn.wire).toBe(false)
    const legacyFinish = legacy.beginSave('en', { isFinish: true })
    expect('knew' in legacyFinish.wire).toBe(false)
    expect('knew_clear' in legacyFinish.wire).toBe(false)
  })

  it('learns cleared on 409 resend (including empty knew) and drops gone editions', () => {
    const session = new PositionSaveSession()
    session.seed([pos('en', 2, 'w1')], { kind: 'atIndex', index: 0 })

    const p1 = session.beginSave('en')
    expect(p1.wire.knew_clear).toBeNull()
    expect(session.onConflict(p1, [], () => false, 'c1')).toEqual({
      kind: 'resend',
      isRetry: true,
    })

    const retry = session.beginSave('en', { isRetry: true })
    expect(retry.wire.knew).toEqual({})
    expect(retry.wire.knew_clear).toBe('c1')

    const empty = new PositionSaveSession()
    empty.seed([], { kind: 'none' })
    const e1 = empty.beginSave('en')
    expect(empty.onConflict(e1, [], () => false, 'c2')).toEqual({
      kind: 'resend',
      isRetry: true,
    })
    expect(empty.beginSave('en', { isRetry: true }).wire).toMatchObject({
      knew: {},
      knew_clear: 'c2',
    })
  })

  it('learns cleared on 409 acceptOnScreen and on markOfferDrawn (not before banner draws)', () => {
    const acceptSession = new PositionSaveSession()
    acceptSession.seed([], { kind: 'none' })
    const a1 = acceptSession.beginSave('en')
    const onScreen = pos('en', 3, 'w2')
    expect(
      acceptSession.onConflict(a1, [onScreen], (p) => p === onScreen, 'c1'),
    ).toEqual({
      kind: 'acceptOnScreen',
      position: onScreen,
    })
    expect(acceptSession.beginSave('en').wire).toMatchObject({
      knew: { en: ['w2'] },
      knew_clear: 'c1',
    })

    const offerSession = new PositionSaveSession()
    offerSession.seed([], { kind: 'none' })
    const o1 = offerSession.beginSave('en')
    const offScreen = pos('en', 4, 'w3')
    expect(offerSession.onConflict(o1, [offScreen], () => false, 'c2')).toEqual(
      {
        kind: 'offer',
        offered: offScreen,
        answer: [offScreen],
        cleared: 'c2',
      },
    )
    const beforeDraw = offerSession.beginSave('en')
    expect(beforeDraw.wire.knew_clear).toBeNull()

    offerSession.markOfferDrawn(offScreen, [offScreen], 'en', 'c2')
    expect(offerSession.beginSave('en').wire).toMatchObject({
      knew: { en: ['w3', beforeDraw.id] },
      knew_clear: 'c2',
    })
  })

  it('learns cleared on 409 drop without reverting a newer known clear', () => {
    const session = new PositionSaveSession()
    session.seed([], { kind: 'none' })
    const p1 = session.beginSave('en')
    const p2 = session.beginSave('en')
    expect(session.onConflict(p1, [], () => false, 'c1')).toEqual({
      kind: 'drop',
    })
    expect(session.beginSave('en').wire.knew_clear).toBe('c1')

    expect(session.onConflict(p2, [], () => false, 'c2')).toEqual({
      kind: 'drop',
    })
    expect(session.beginSave('en').wire.knew_clear).toBe('c2')
    // A late older conflict carrying c1 must not overwrite c2.
    session.markOfferDrawn(pos('en', 1, 'w1'), [pos('en', 1, 'w1')], 'en', 'c1')
    expect(session.beginSave('en').wire.knew_clear).toBe('c2')
  })

  it('uses prepared.turnKnewClear for classifying a 409 when a newer clear is already known', () => {
    const session = new PositionSaveSession()
    session.seed([], { kind: 'none' })
    const preClear = session.beginSave('en', { isFinish: true })
    expect(preClear.turnKnewClear).toBeNull()
    const newer = session.beginSave('en')
    expect(session.onConflict(newer, [], () => false, 'c1')).toEqual({
      kind: 'resend',
      isRetry: true,
    })
    // preClear is not newest and its turnKnewClear (null) != 'c1', so it drops.
    expect(session.onConflict(preClear, [], () => false, 'c1')).toEqual({
      kind: 'drop',
    })
  })
})
