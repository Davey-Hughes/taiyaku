// The test counts `docs/status.md` states, for the two scripts that read them:
// status-test-count.mjs compares them with a run, and ci-changes.mjs asks
// whether a branch moved one.

// Each live claim, with the prose that identifies it. Anchored on distinctive
// wording rather than on a line number, which every edit above them shifts.
export const CLAIMS = [
  // The leading count word is matched as `\w+` rather than spelled out, for
  // the same reason the comment on the next claim gives: it is exactly the
  // thing that drifts.
  { name: 'the crate summary', pattern: /\w+ crates, ([\d,]+) tests/ },
  // The leading count word is matched as `\w+` rather than spelled out.
  // That word is exactly the thing that drifts — `status.md`'s own open-items
  // section records the same word going wrong — so anchoring on it makes this
  // check fail with "claim not found" every time the number of standing checks
  // changes, which is a false alarm about the wrong thing.
  { name: 'the corpus-check sentence', pattern: /\w+ of the ([\d,]+) are standing checks/ },
]

export const statedCounts = (text) => CLAIMS.map((claim) => text.match(claim.pattern)?.[1])
