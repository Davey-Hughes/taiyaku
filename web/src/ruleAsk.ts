/**
 * What another screen asks the rule editor to open with: a rule it fills in,
 * unsaved, or a stored rule to open. Neither screen holds the other, so the
 * ask is held here between the press that makes it and the editor that takes
 * it; taken once, so a later visit opens the editor as it stands.
 */
import type { Rule } from './rules'

export type RuleAsk = { draft: Partial<Rule> } | { open: number }

let asked: RuleAsk | undefined

export function askRuleEditor(ask: RuleAsk): void {
  asked = ask
}

/**
 * The ask, left in place: a component's first render can run twice before its
 * effect runs, and each must find it. [`clearRuleAsk`] takes it away.
 */
export function peekRuleAsk(): RuleAsk | undefined {
  return asked
}

/** Forget `ask`, where it is still the one held. */
export function clearRuleAsk(ask: RuleAsk | undefined): void {
  if (asked === ask) asked = undefined
}
