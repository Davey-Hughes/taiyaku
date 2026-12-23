# Backups and restoring

The database is the only copy of notes, collections, tags, external ids, users
and read history — a sidecar export carries none of those, so it is not a
backup and `taiyaku library backup` is.

## Taking a backup

```sh
taiyaku library backup                    # -> <db parent>/backups/library-<stamp>.db
taiyaku library backup --keep 7           # ...and delete all but the seven newest, leaving those taken before a migration
```

In the container, the same commands run through `docker exec`:

```sh
docker exec taiyaku taiyaku library backup --keep 7
```

It is SQLite's own `VACUUM INTO`, so the server does not have to stop.

There is no schedule inside the server. A cron entry runs this. `--out DIR`
writes somewhere else, and the settings screen will not list what lands there
— it can only compute the one directory beside the database.

**The database is in WAL mode**, so a backup tool that copies files must stop
the container first. `taiyaku library backup` is the alternative that does not
need one.

## The Backup screen

The Backup screen, at `/config/backup`, takes one, lists what exists with a
download link each, and says the four things a button cannot: restore is out
of band, a backup is the whole database — password hashes included — a sidecar
export is not a backup, and the schedule is the cron entry above; the only
backup the server takes by itself is the one before a migration.

## Backups before a migration

An open that migrates the database backs it up first, to `<db
parent>/backups/library-<stamp>-before-v<N>.db`, `N` being the version it
migrates to, and refuses to migrate if that backup fails.

The database also holds the tables behind character cards, which tell a reader
who a name in a book is. They belong to
[haiyaku](https://crates.io/crates/haiyaku), which reads characters out of books,
and have a schema version of their own. Taiyaku fills in none of them itself, so
in a new library they are empty and no card shows. An open that makes or
migrates those tables while taiyaku's own schema has nothing to migrate (a new
library file takes none) takes `library-<stamp>-before-haiyaku-v<N>.db` there
instead, `N` being haiyaku's schema version, and if that backup fails it opens with character cards off
rather than refusing. `--keep` never deletes either kind; delete them by hand.

A migration that fails is tried again at the next open, which takes no new
backup while the database file and its `-wal` are unchanged since the newest
backup of the same kind and `N` and that one opens at the database's version.
Unchanged is judged by the later of each file's modification and change times,
so a write or a `chmod` after the backup makes the next open back up again,
and so does a move where the filesystem sets the change time on a rename.

A copy cut off part way stays there as a hidden
`.library-<stamp>-before-v<N>.db.partial` (or `-before-haiyaku-v<N>`), never
listed or pruned; delete it by hand.

## Restoring

Restore is out of band on purpose: stop the server; move `library.db`, and any
`library.db-wal` and `library.db-shm`, aside; move the backup in as
`library.db`, owned by the account the server runs as; start it. [Rolling back
across a migration](server.md#rolling-back-across-a-migration) gives the
container's steps, and why the `-wal` goes too.

## Custom covers

Uploaded custom covers live in `<db>.custom-covers/`, outside `--cache`. The
directory name includes the database extension: `/data/library.db` uses
`/data/library.db.custom-covers/`.
The server syncs the cover file and its directory before committing the
database reference.

`taiyaku library backup` creates a SQLite snapshot without the cover files.
For a full backup, stop the server and any other writers, then take the
database snapshot and copy its matching cover directory before resuming
writes. Keep the two copies together.

On restore, move the existing cover directory aside along with the database
files, then restore the matching snapshot and cover directory. If you rename
the database on restore, rename its cover directory to match: `reading.db`
uses `reading.db.custom-covers/`.
