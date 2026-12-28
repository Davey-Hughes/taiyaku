import { expect, it } from 'vitest'
import {
  askRuleEditor,
  clearRuleAsk,
  peekRuleAsk,
  type RuleAsk,
} from '../src/ruleAsk'

it('keeps an ask made after the one that is being taken away', () => {
  const [first, second]: RuleAsk[] = [{ open: 1 }, { open: 2 }]
  askRuleEditor(first)
  expect(peekRuleAsk()).toBe(first)
  askRuleEditor(second)
  clearRuleAsk(first)
  expect(peekRuleAsk()).toBe(second)
  clearRuleAsk(second)
  expect(peekRuleAsk()).toBeUndefined()
})
