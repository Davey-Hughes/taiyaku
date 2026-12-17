# Proposal feedback during imports

## Intent

An administrator importing manga should see new proposals without having to
act on one first, be able to review a comparison without chasing moving
controls, and know what is happening after Accept. The administrator can
keep reviewing proposals while the server applies earlier decisions.

## Approaches

1. **Apply automatically in the background (chosen).** Accept saves the
   decision and queues work. Several decisions can share a library update.
   This needs server-side coordination, but works even if the administrator
   leaves the page and needs no scheduled or manual scan.
2. **Wait for the next scan and label the wait.** This is simpler but leaves
   the delay in place, possibly indefinitely with scheduling off.

## Reviewing proposals

- Refresh the administrator's badge and any open inbox on the scan feed's
  completion signal, including external scans and library changes from
  matching. Keep the existing refresh after a decision. Reconcile the count
  on entering the inbox. Count open proposals with the badge's usual score
  threshold, independently of the selected tab and filters.
- Keep the list usable during refresh. Ignore stale responses, preserve
  filters, focus and edits on a still-open proposal, and close a row that
  disappears. On an observed library change, disable Accept and recheck
  the preview with the edited inputs. Keep server-side validation at accept
  time; the preview is an estimate, not a lock on the library or a version
  that must match exactly. A failed refresh must not silently replace the
  count with zero.
- Expand once on request. Reserve space for the two sides and the form at
  the current viewport width, including the existing thumbnail boxes. Keep
  the comparison anchored while evidence arrives. Reserve the preview area
  and show the fixed explanation of what happens to volumes and reader data
  without waiting for the dry run. Avoid pushing Accept down when a short
  loading line becomes the full explanation. Allow long content, refusals
  and errors to wrap without clipping. Accept remains disabled until the
  current preview allows it.
- Update the preview and warning to explain that accepting applies the rule
  automatically. Preserve the information about what moves, what can be
  discarded and when the library will refuse a move.

## Accepting and applying

The web administrator's Accept action saves the rule through the existing
validation and permissions. Show “Accepting…” until the server answers.
Refusal keeps the form and explains the problem. Success removes the row
from Open and gives immediate feedback that the decision is saved. A later
failure to apply it must never prompt a second Accept.

Apply the current rules to recorded library data, without walking the
directories again or replacing the rule list. Use the same protections for
paused directories, manual edits and reader data as the normal library
update. Refresh the served catalog and notify open views after a successful
update. Let the existing fingerprint and match passes run under their usual
library settings. The CLI's accept command and the matching algorithm are
outside this change.

### Coordination and recovery

Record an outstanding update in SQLite in the same transaction as a web
accept. Keep a per-store sequence of accepted decisions and a high-water
mark for completed updates, not a job per volume. Include the decision
sequence alongside `rule_id` in the successful response. The server
starts a single worker on demand and resumes outstanding work at startup.
An accept that fails validation enqueues nothing.

Wait behind other library work without holding a database transaction.
Follow the match pass's lock order: `LibraryJob`, working connection, then
the cross-process derive lease. Capture the outstanding sequence under
the lease before loading the current rules. One `derive_with` using
`Documents::Reconcile` covers that batch. Decisions recorded after the
cutoff require another pass, even if the current pass happened to see
them. Recheck when the worker exits so an accept cannot lose its wakeup.
Respect subsequent rule edits or removals; never resurrect a saved rule.

Refresh the registry before publishing completion. Use the existing feed
invalidation for changed views, including on failure after partial writes.
Advance the completed sequence only after a successful derive and registry
refresh. If refresh fails, say that the store was updated but the catalog
could not be refreshed. Retry the whole idempotent update in that case.
Retain the last batch result with its sequence and surface derive warnings
such as refused moves alongside the update. The result describes a library
update with current rules, not proof of a particular rule winning a field.
After interruption a repeated derive is safe; do not repeat the accept.

Report failure distinctly, including a worker panic. Persist the failed
cutoff. Restart resumes interrupted work, but a recorded failure stays
paused until Retry or an acceptance beyond that cutoff, including one
saved while the failed pass ran. Either queues all outstanding work once.
On derive failure say the rule is saved and the library may be partly updated.
Only administrators can request retries and see the application state.
Expose waiting, applying, latest result and outstanding work through the
existing shared scan feed for admins; keep terminal results observable
even if a whole pass finishes between polls. Ask for a fresh feed on
acceptance and use its active polling interval while waiting or applying.
Loss of contact shows status as unavailable until the feed recovers.

## What the administrator sees

Use a compact status in the web shell, visible on Proposals and while
browsing the library. It must not shift the inbox or cover its controls.
Keep it independent of the row that disappears on acceptance. Use a polite
live region for phase changes, not a stream of announcements for every
count. The reader itself stays clear of administrative UI. Returning to the
inbox or reloading while work is active recovers the server's current state.

For example, these are successive states, not three stacked notices:

```text
Oshi no Ko · Accepted — waiting to apply
Oshi no Ko · Applying edition changes…
Library updated after accepting Oshi no Ko
```

When several decisions are being applied together, use their count. Show
actual library-wide activity separately while relevant, for example
“Library · Matching editions · 30 of 363”. Reuse the existing progress
feed. Those counts describe the library, not volumes of Oshi no Ko. A
disappearing job, network failure or idle lock is never evidence that
editions joined. Do not estimate percentages or claim all volumes matched.
Use the target title for a single acceptance in the accepting tab. After
reload or in another tab, use “1 proposal” instead. Count **decisions**, not
rows removed: a rule can answer several proposals. Show a short completion
notice only for an observed update; never replay an old success on startup.
Keep the latest failed or warning-bearing result on Proposals even across
a later clean batch, with its sequence so it is clearly historical. Allow
local dismissal for that result. A newer problem report can replace it;
this is not an audit log.

## Checks and builder choices

- Exercise an accept with scanning off, a busy library, rapid accepts,
  another decision during a running update, a refused accept, a server
  restart and retry after failure. Verify the resulting editions and
  preservation of reader data, not only the progress messages.
- Check the badge and open inbox after a scan without clicking a proposal,
  including stale responses, a filtered inbox and an edited form. Check
  status across navigation and that non-admins receive no proposal details.
- In a real browser, delay evidence, preview and images independently at
  narrow and wide widths. Check positions of the expanded header, fields
  and action through the delayed responses, including wrapped text and
  refusal. Verify the guide describes the new web behavior separately
  from CLI acceptance.
- The builder chooses component boundaries, precise wording, responsive
  dimensions and test fixtures within these constraints.
