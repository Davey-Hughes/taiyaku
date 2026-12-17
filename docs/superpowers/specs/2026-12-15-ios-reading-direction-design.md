# Reading direction by library and series on iOS

Choose a direction once for a library, then handle exceptions once per series.
Changing one comic must not change the next unrelated one. An iPhone and an
iPad using the same Taiyaku account should agree after syncing, including
when opening a download or resuming from Continue Reading.

## Approaches

1. Device-only settings are simple and work offline, but require repeating
   every choice on every device.
2. Syncing library and series choices alone leaves two devices free to
   disagree whenever the library defaults conflict or none is set.
3. **Chosen: sync all three levels per Taiyaku server account.** This needs
   server storage and offline reconciliation. For OPDS and local imports all
   three levels stay on the device. Neither [OPDS 1.2](https://specs.opds.io/opds-1.2)
   nor [OPDS 2.0](https://specs.opds.io/opds-2.0) standardizes writing a
   reader's personal preferences back to the catalog.

## What readers see

In iOS Settings, Reading Direction lists each Taiyaku account with its global
default and libraries, plus a local section for OPDS and imports. Use the
source name to distinguish accounts. A non-Taiyaku source counts as one
library. The local section shares one device default.

| Control | Choices |
| --- | --- |
| Account or device default | Right-to-left, Left-to-right |
| Library or local source | Use global (RTL/LTR), Right-to-left, Left-to-right |
| Series detail and reader | Automatic (RTL/LTR), Right-to-left, Left-to-right |

Show the actual inherited direction in parentheses. The reader's direction
control opens the same choice as series detail, labelled for the whole series
or just this title for a standalone. Apply the choice immediately, keeping the
current page. Automatic removes the override; an explicit choice stays pinned
even when equal to today's default. Use global removes a library choice.

## Resolution

1. An explicit series choice wins for every volume and edition, including
   future volumes. A standalone is its own single-title series.
2. Otherwise collect the explicit directions of all visible libraries
   containing the series, regardless of where the reader opened it. Ignore
   libraries set to Use global. If the choices agree, use that direction.
3. If no library chooses a direction, or if both directions occur, use the
   account's global default. Apply the same rule with device settings locally.

Use the cached catalog's series memberships, refreshed with the catalog,
including for offline reads. A partial search result or scoped detail fetch
must not replace the complete memberships. Resolve on every reader entry and
volume transition. A background sync changes the next open, never flips pages
mid-session. An explicit local action in the reader takes effect immediately.

## Implementation choices proposed for this design

**Scope.** Only the iOS manga reader and its Taiyaku backing API. No EPUB
writing-mode changes, web preference changes, iCloud, or generic settings
service. Direction governs reader navigation, spreads and the filmstrip.
Keep `work.reading` as the input to edition mapping and server progress slot
conversion. A layout or instant-turn change must not write a direction; split
the direction callback from the whole-preferences write in `MangaReaderView`
and `AppRouter`.

**Identity.** Use server library and series IDs, and work identity for
unfiled standalones, never display titles or device source IDs on the wire.
On device scope the cache and pending edits to the source and verified server
account. Replacing a server or account must not replay its edits into another.
For OPDS use a single source-scoped identity builder across catalog refresh,
direct streaming, and downloads, reusing the adapter's series grouping and
falling back to publication ID without grouping. Never save against the
shared `opds-browse` placeholder. Prefer known catalog membership over a
partial OPDS feed. When a previously standalone publication acquires a
series, retire its title choice and use the series rule; never silently apply
the old title choice to siblings. Local imports use their catalog grouping
or individual item ID. Keep overrides through routine refreshes.

**Downloads.** Save the stable direction target and last known memberships
with downloads, updating them when authoritative catalog data changes. For
existing downloads recover these from the catalog when possible. If neither
source identifies the title's grouping, use the account or device default
(and local source default when available). Label any direction change
“This session only” until identity is recovered on a subsequent open.
Never save against the shared `offline-downloads` placeholder.

**Server.** Add an append-only library database migration and a dedicated
`/api/me/reading-direction` resource. GET returns the current user's complete
visible preferences (global, libraries, series and standalone exceptions).
PUT changes one typed target, taking `rtl`, `ltr` or, for an exception, null
to clear. Derive the user from the request, check target visibility on read
and write and remove rows with their account or target. Do not edit catalog
metadata. Share JSON examples under `docs/contracts/` between Rust and iOS.

**Migration.** Preserve the current iOS global value as the device default
(RTL on a new install). Until first sync it also seeds each Taiyaku account
locally. Initialize a missing server default atomically only if absent; an
existing account preference wins over any device seed. An explicit user edit
is a normal write, never a seed.

**Offline and concurrent edits.** Persist the choice and pending write
together before attempting upload. Read locally, without waiting for a network
request. Send on edit; retry and refresh on foreground and source refresh.
Serialize per account, coalesce edits per target, and overlay pending edits
including clears on fetched data. Acknowledge only the edit sent. After
successful writes fetch the complete snapshot, replacing clean cached values
so remote clears propagate. Different targets merge independently; for the
same target the last write accepted by the server wins, including a late
offline edit. No device clock comparison. A server revision per target,
including cleared targets, and a write ID allow detecting stale retries:
retry the same request after uncertain delivery, never replay an already
accepted edit over a later one. Make the exact retry protocol and table
layout builder decisions.

Keep local choices usable during outages and on older servers; indicate
local-only status for unsupported servers and recheck on source refresh.
For a server that has never supported sync, keep local choices separate
from ordinary pending writes. On first support, seed explicit local choices
only for targets never set on that account, atomically like the global seed.
Existing server choices, including intentional clears, win. Only migrate
choices bound to the same verified account. Do not mistake a network error
for an unsupported server.
Never queue a server write for OPDS or imports. Drop cached inaccessible
targets on authoritative refresh; stop retrying a rejected or deleted target.
Transient failures preserve state. No request should delay opening the reader.

## Evidence needed

- Rust tests for persistence, first-device races, account isolation, visible
  targets, independent edits, retries, resets and deletion.
- Swift tests for overlapping memberships, ignored inherited values, explicit
  pins and clears, account changes, offline relaunch, legacy defaults, older
  servers and out-of-order acknowledgements. Prove two clients converge.
- Exercise the series menu and reader across volumes, editions, search,
  downloads and Continue Reading. Verify page position, progress and independent
  layout settings. Test OPDS direct and downloaded copies plus two unrelated
  streams and local titles. Check that local choices send no preference traffic.
- Update `clients/ios/README.md` and server documentation, run the repository gate
  and iOS checks separately, and exercise a real library before merge.
