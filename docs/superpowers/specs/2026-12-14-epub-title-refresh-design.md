# Refresh scanned EPUB titles

Correcting an EPUB's `dc:title` should correct its library title on the next
scan. This includes books whose last scan already recorded the correction:
the catalog can still say `test` while the scan entry says `Essays and
Reviews` or `The Confidence-Man`. No further edit to the file should be
needed.

## Approaches

Editing the two titles by hand would make them overrides and leave other
books vulnerable to the same problem. Refreshing every derived title would
also rename works when files move. The chosen approach is to refresh from
EPUB metadata during derivation, using the title already read by the scan.

## Behavior

Use the same source that names a new work: the first member in natural order
of its hub edition. Refresh only when that source supplies a nonempty title
from a reflowable EPUB. Keep the existing behavior for title rules, chapter
entries, volume ranges, imported sidecars and file-name fallbacks. A missing
title does not erase an existing one.

Update the derived title under any manual title so that clearing the edit
reveals the latest metadata. Keep the work ID, slug, progress and bookmarks.
The scan must neither group books by metadata nor change the EPUB itself.

## Verification

Exercise both a changed file and an already-correct scan entry with a stale
catalog title. A subsequent derive must leave the corrected row alone.
Verify on isolated copies of both books before release.
