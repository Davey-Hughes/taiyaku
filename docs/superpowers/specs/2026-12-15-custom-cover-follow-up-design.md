# Custom cover writers, reader probes and artwork ownership

This amends [custom covers](2026-12-14-custom-covers-design.md) and
[isolation](2026-12-15-custom-cover-isolation-design.md). Keep migration
047, the API, grant rules, 16 MiB limit and database-specific directories.

## Approaches

Use SQLite's writer lock rather than a separate lock file. File sync can
delay another writer, but independent processes already agree on this lock.
After validation releases its permit, take `BEGIN IMMEDIATE` before the
target recheck and file reuse or creation. Commit the reference before
collecting the previous digest. For both replacement and reset, check for
remaining references and unlink under a new immediate transaction. A failed
commit must never strand a live reference without its original.

Queue AVIF dimension checks with the resize. AV1 sequence maxima are not
necessarily the picture dimensions, and constructing the decoder reads a
picture. Preserve active and prefetch priorities, permit lifetime through
blocking work, cache hits, original bytes for fits and cheap non-AVIF probes.

## Artwork ownership

An emptied chapter entry contributes neither work nor edition artwork to a
numbered volume, just as its hand title stays off the volume. Ordinary merges
still fill empty targets. A partial edition move carries only its own
override; copying work art would affect unrelated editions. The destination
wins conflicts.

Show the target selector for multiple editions or one with its own override.
After resetting that override, return to work-only controls. This keeps the
ordinary single-edition panel simple without trapping a surviving override.

Include dav1d's BSD-2-Clause notice alongside libarchive's. Scoped iOS cover
cache invalidation is separate Mac work.
