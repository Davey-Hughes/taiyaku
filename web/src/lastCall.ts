/**
 * One function's last answer, kept between renders.
 *
 * What `App.tsx` uses where `useMemo` would be the tool and cannot be: every
 * hook in that component sits above its `if (!session) return null`, and the
 * resolver and the edition on show are bound below it. A plain object, held in
 * a `useRef`, so the rule for when an answer is reused stays a pure function
 * with tests. `alignedPairs.ts`'s `alignedBreaksCached` is the same memo,
 * written out for one function.
 */
export interface LastCall<R> {
  args?: readonly unknown[]
  value?: R
}

/** Nothing remembered yet: what the `useRef` holding one starts from. */
export function lastCall<R>(): LastCall<R> {
  return {}
}

/**
 * `compute(...args)`, or its last answer where every argument is the same.
 *
 * "The same" is `Object.is`, except that two lists holding the same items are
 * the same list: `regroup.ts`'s `breaksFor` answers a fresh `[]` for every
 * volume nobody has broken. One level only. Written during render, which is
 * safe because the answer is a pure function of the arguments: a render React
 * throws away leaves an entry that is right for its own arguments.
 */
export function remember<A extends readonly unknown[], R>(
  memo: LastCall<R>,
  compute: (...args: A) => R,
  ...args: A
): R {
  const last = memo.args
  if (
    last !== undefined &&
    last.length === args.length &&
    args.every((arg, i) => same(arg, last[i]))
  ) {
    return memo.value as R
  }
  const value = compute(...args)
  memo.args = args
  memo.value = value
  return value
}

function same(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true
  return (
    Array.isArray(a) &&
    Array.isArray(b) &&
    a.length === b.length &&
    a.every((item, i) => Object.is(item, b[i]))
  )
}
