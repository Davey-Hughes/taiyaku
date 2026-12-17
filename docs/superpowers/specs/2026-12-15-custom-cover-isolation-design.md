# Custom cover isolation and decode limits

This amends the [custom cover design](2026-12-14-custom-covers-design.md)
for original file storage and upload validation. One database must never
delete another's originals. Uploads must share the reader's decode budget.

## Approaches

Use a per-database directory. A single store with one owner would prevent
two `--db` files sharing a parent; special-casing `library.db` would give
the default database a different backup rule from every other database.
The chosen rule costs one copy per database when libraries share artwork.

## Storage

Append `.custom-covers` to the complete database path, preserving the
extension and native filename bytes. `/data/library.db` uses
`/data/library.db.custom-covers/<sha256>`. Keep deduplication, reference
checks, write serialization and deletion local to that database.
Keep the originals outside cache management. No schema or API change.

Back up the database and its matching directory together while writes are
stopped. Rename both together on restore. Anyone who tested the unpublished
shared `custom-covers/` layout can copy the originals to each corresponding
directory; never move or delete the shared files automatically.

## Uploads

Check permissions and target existence first. Wait asynchronously for
a background slot from the existing generation limiter, holding no database
lock. Move the permit into the blocking decode so it survives a cancelled
request. Release it on success or failure before taking the write lock.
Keep the target recheck under that lock and the existing response codes.

Prove isolation by clearing the same image in only one of two sibling
databases. Prove backpressure by holding all generation permits, observing
a queued upload, then releasing the permits and checking the response.
