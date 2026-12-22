# Running it on a server

The repository builds one image: the server, with the web app it serves. CI
pushes it as `forge.daveynet.xyz/davey/taiyaku:sha-<first 7 of the commit>` on
every merge to `main` whose pipeline passes, and as `:latest` when that commit
is main's tip. Every Sunday, and on a manual dispatch on `main`, it rebuilds
main's tip with a fresh `runtime` stage and re-pushes its `sha-` tag and
`:latest`, so patched Debian packages ship in a week with no merge; a dispatch
on another branch runs the checks and skips the image job. It listens on 8484
and runs as uid 99, gid 100 (Unraid's `nobody:users`).

## What to map

The container needs three mappings:

| Container | What | Back it up? |
| --- | --- | --- |
| `/config` | `taiyaku/library.db` and `taiyaku/backups/`: accounts, reading positions, notes, corrections | yes — it is the only copy |
| `/cache` | covers, tiles and reading-size pages, swept daily to a 10 GiB cap by default | no — all of it regenerates |
| `/media` | the share your libraries' directories are in | it is your library |

## A compose file

A compose file in the shape this repository is meant to be deployed with:

```yaml
services:
  taiyaku:
    image: forge.daveynet.xyz/davey/taiyaku:latest
    container_name: taiyaku
    restart: unless-stopped
    ports:
      - 55006:8484
    environment:
      TAIYAKU_TRUSTED_PROXY: ""   # empty trusts nobody; fill it in as described below
    volumes:
      - /mnt/user/appdata/taiyaku/config:/config
      - /mnt/user/appdata/taiyaku-cache:/cache
      - "/mnt/user/media 1:/media"
    labels:
      - wud.watch=true
      - wud.watch.digest=true
      - wud.trigger.include=docker.redeploy
```

`/config` and `/cache` must be writable by 99:100. Create them before the
first start, because a directory Docker creates for you is `root:root`. A
root-owned `/config` makes the container exit with a permission error; a
root-owned `/cache` only warns and keeps serving, regenerating every page each
time:

```sh
mkdir -p /mnt/user/appdata/taiyaku/config /mnt/user/appdata/taiyaku-cache
chown 99:100 /mnt/user/appdata/taiyaku/config /mnt/user/appdata/taiyaku-cache
```

## First start

Give the first account a password from the host:

```sh
docker exec -it taiyaku taiyaku library user promote davey
```

Then sign in and make the libraries on Configuration → Libraries. Each is made
from a name and one directory, picked in a browser that starts at `/media`:
the image sets `TAIYAKU_DIRS=/media`, and the browser lists nothing outside
it. More directories are added on the library's page with Add directory…. How
directories combine, and when each is scanned, are in [Libraries and
scanning](libraries.md): [copies and spares](libraries.md#copies-and-spares)
and [scan schedules](libraries.md#scan-schedules).

### Which directories the browser lists

`TAIYAKU_DIRS` is a `:`-separated list, because a directory's path can hold a
space or a comma. `taiyaku serve --dirs DIR`, repeatable, sets the same list
on the command line and wins over the variable. `serve` refuses to start while
`TAIYAKU_FOLDERS`, the variable's old name, is set.

The image does not create `/media`, so a container that maps nothing there
browses nothing, and `serve` prints each path it was given that is not a
directory. A `TAIYAKU_DIRS` that is set and empty replaces the image's default
and lists nothing. A deployment that mapped its share at `/library` before
sees an empty browser until it maps `/media` or sets `TAIYAKU_DIRS` to where
the share is. A relative directory is taken from the one the server runs in.

## Scanning from the host

To scan from the host, for a script:

```sh
docker exec taiyaku taiyaku library scan --add /media/Manga/Volumes --library Manga
```

A scan from the host and the server's own scan derive one at a time: whichever
comes second waits for the other, and while the server's waits, its directory
reads `waiting`, unless it scanned empty while the store held entries for it:
that scan was refused, and the directory reads `refused`. Inside the server,
scans and the other library jobs run one at a time, so a scan pressed or
scheduled while one runs reads `waiting` until its turn, then what its last
scan left until its walk records. The command must run on the same host as the
store, inside the server's container with `docker exec` or on the NAS itself:
the store is a SQLite database in WAL mode, which cannot be shared across
hosts.

What `--library` does, with and without it, is in [Scanning a
directory](libraries.md#scanning-a-directory).

## Hand corrections beside the files

A root with `keeps_documents` turned on (it is off by default) writes hand
corrections beside it, in `.taiyaku/`, and for that its directory must be
writable by 99:100; when it is not, they stay in the database and the save
answers `persisted: false`.

## The cache

At startup and every 24 hours, the server sweeps `/cache`. It first looks
for files keyed to digests the library no longer holds and for staging files
left by older processes. It then evicts the least recently used renderings,
books and alignments while the cache is over its cap. Books and alignments
share a daily refresh per tracked cache file across disk restores and
memory hits. A cached book response or an unchanged (`304`) response can
also refresh its files when the server still has their verified keys; a
validator can outlive those keys, for example after a restart. When an
archive or its catalog revision changes during a fresh render, the server
can send the rendered book without a validator or progress evidence.

The cap is 10 GiB. `TAIYAKU_CACHE_MAX`, or
`--cache-max`, which wins over it, sets another: a byte count, optionally
followed by `K`, `M`, `G` or `T` (powers of 1024), or `0` for no cap. The
sweep orders candidates from its initial listing, then rechecks each
before deleting it. A file found refreshed or replaced is left for a later
sweep. The check and deletion are separate operations, and paths absent
from the listing are outside that sweep's tally. Changed files, unrecognised
files, young staging files and files that could not be checked or deleted
can leave the result above the cap. Each sweep prints one line saying what
it deleted and what its tally leaves, or why it could not sweep.

On upgrading to the split book cache versions, browsers revalidate book
documents once with new ETags, and the server recomputes each alignment the
first time its pair is opened. Kept read books still use version 6, as do
book image URLs and validators.

Each library database needs a cache root of its own. Every server started
without `--cache` uses the default, `$XDG_CACHE_HOME/taiyaku`, and every one
started with no `taiyaku.json` sweeps it, deleting the renderings of files its
own database does not hold. So when servers over different databases share the
default, each one that sweeps deletes the others' renderings; nothing is lost
but the work of making them again.

## PDF memory

A build with the `pdf-hayro` feature draws a PDF's pages in a helper process,
one for each PDF open, which reads the whole file into memory. It keeps the
open PDFs under a budget: 1 GiB unless `TAIYAKU_PDF_MEMORY`, or `serve
--pdf-memory`, which wins over it, sets another, in the same form as the
cache's cap but above 0. The budget counts each helper whole: its file, what
parsing the file takes and the process, which comes to the file's size and 35
% more, plus 80 MiB. A PDF that would overrun the budget waits for the helpers
in use to be let go, and one whose helper is larger than the whole budget is
held alone. The budget bounds the helpers held, not the pages they draw, so
set it above the largest PDF read often, plus its 35 % and 80 MiB: a file
whose helper is larger than the budget is let go once no page of it is being
read, so each later page read starts a helper that loads and parses the whole
file again, and first clears every other PDF not in use out of memory. So the
budget is not a cap on memory: it bounds the helpers kept open between page
reads, not the peak of one read, which loads a file larger than the budget
whole, and it leaves out the server's own memory. A server with memory to
spare can raise it, as `TAIYAKU_PDF_MEMORY=4G`. A page's draw is stopped at 30
s, or at 1 GiB of memory past what the budget counts for its file's helper,
and stopping it costs that file's helper alone: the rest of its file still
reads. A page stopped at the memory limit of a helper that has taken a job
before is drawn once more on a fresh one. Besides any wait for room in the
budget or among the helpers, or for its turn, a page read that has to start
its file's helper first waits up to 30 s plus 64 s for each GiB of the file,
rounded up to a whole second, for the helper to open the file, then up to 30 s
for the draw, and a page drawn once more on a fresh helper, because a used one
ran short of memory in this draw or after its last, can take both again. At
most 4 pages draw at once, fewer on a machine with fewer cores, and at most 16
helpers run. Every command takes the variable, and a value that is not a size,
or is 0, refuses to start. A build without the feature accepts both and reads
no PDF.

## Server-rendered first paint

The image enables server-rendered first paint for all eleven signed-in shell
routes listed in `docs/contracts/document-routes.json` (Library, series, work
curation at `/works/<slug>` for administrators, Proposals, Account, About and
the five Configuration tab routes) when it has the browser's presentation
preferences (`taiyaku_display` version 2), the sidebar groups you have
collapsed among them. Rust still serves HTTP and starts a private Node worker
from `/app/web-renderer` alongside the matching assets in `/app/web`. Set
`TAIYAKU_SSR: "0"` in Compose's `environment` to serve the static app entry
instead. The app also falls back to that entry if the renderer is missing,
incompatible or unavailable, and on the first visit if the browser needs to
save its preferences. An API-only `taiyaku serve` needs no Node; a standalone
`serve --web DIR` with only the static build or without Node on `PATH` still
runs the client-rendered app. To enable rendering on a standalone install,
build both artifacts with `pnpm run build:renderer` from `web/`, keep the
matching renderer in the sibling `DIR-renderer`, and put Node 26 on `PATH`.

To check first paint locally, sign in, open a supported page, then use the
browser's developer tools to block the app's hashed entry JavaScript request
and reload. Before unblocking it, evaluate
`document.querySelector('#root[data-protected-document]') !== null` in the
console. `true` means the server rendered the document; `false` means the
static entry was served. Hydration can remove the marker, and a static
response that renews the session cookie can also send `Cache-Control: private,
no-store`. Unblock the entry script and reload to resume using the app. If an
eligible reload consistently serves the static entry, check the matching
files, proxy settings and SSR switch. Share only the boolean result.

## Account reading direction

`GET /api/me/reading-direction` returns the signed-in user's `user_id` and
`entries`. Each entry has a `target`, `direction` and per-target `revision`.
The targets are `{"kind":"global"}`, `{"kind":"library","id":3}`,
`{"kind":"series","id":42}` and `{"kind":"work","slug":"one-shot"}`. A library
must exist and be granted; a series needs at least one visible, nonmissing
work; a work target must itself be visible, nonmissing and outside any series.
A visible entry with `"direction":null` records a reset to the inherited
direction. An absent entry was never set or is no longer visible.

`PUT /api/me/reading-direction` takes one `target`, `direction`, `seed`,
`writer` and `sequence`; all five fields are required. Use `"rtl"` or `"ltr"`,
or send explicit `null` to reset a library, series or standalone override. The
global default belongs to this account and requires `"rtl"` or `"ltr"`. A
seed also requires a direction and fills only a target the account has
never set. An existing value or reset wins over a seed.

The last accepted edit wins for each target, including resets. Give each
durable client queue a writer UUID, send one outstanding request at a time
per writer, and assign a positive signed 64-bit sequence at dispatch. Persist
the exact request before sending and retry it unchanged after uncertain
delivery. The server ignores sequences it has already seen or passed for that
writer; start with a new UUID if its counter is lost. PUT answers `204` for an
accepted edit, ignored seed or duplicate, and `404` for a missing or
inaccessible target. Fetch GET after the queue drains to learn the canonical
values and revisions.

On older servers without this GET route, direction preferences stay on the
device. A network or authentication failure does not establish that the API
is unsupported. These preferences leave the catalog's reading direction and
reading progress untouched. See the [shared JSON examples](../contracts/reading-direction.json)
for the snapshot, writes and rejected inputs.

## Account library arrangement

`GET /api/me/library-arrangement` returns the signed-in account's own order of
the libraries it sees, as `{"revision":N,"items":[…]}`. An item is a group,
`{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}`, or a library in
no group, `{"kind":"library","id":15}`. A library has one place, in one group
or at the top level. A library the account sees that no item places comes at
the end, at the top level, in name order (ASCII case folded, then id), so an
account that has saved nothing sees its libraries by name. A library the
account no longer sees is left out wherever it was placed, and a group with
none left is kept, as an empty one is. The revision is 0 until the account
first saves, and an administrator adding or removing a library does not move
it. Any signed-in account reads and saves its own arrangement and no other.
A group's `id` names it within the account alone: each account numbers its
groups from 1, and never gives an id to a second group, even once the first is
deleted.

`PUT /api/me/library-arrangement` takes `{"base":N,"items":[…]}` and replaces
the whole arrangement. A group the account has is named by its `id`, and a new
one is sent without one. A group left out of the save is deleted, and a library
the save does not place goes to the end. The checks run in this order, and the
first that fails answers:

1. A body that is not a save answers `400` with `invalid library arrangement`:
   one that does not parse or has a field the save does not take, one over
   the 2 MiB body limit, one sent without a JSON content type, or one with a
   `base` below 0, an id below 1 or a `null` group `id`.
2. A save that breaks a rule of its own answers `400` with one line:
   `an arrangement holds at most 1000 groups`,
   `library {id} is placed more than once`,
   `group {id} is listed more than once`, `a group needs a name`,
   `a group name is at most 100 characters`, or
   `` a group is already called `{name}` ``, naming the earlier group. A save
   holds at most 1000 groups, a name is trimmed as a library's is, and two
   names clash when they differ only in ASCII case. When a save breaks
   several, the first item that breaks one answers; for the limit, that item
   is the 1001st group.
3. A `base` other than the stored revision answers `409` with the current
   arrangement, the GET body.
4. A group `id` the account has no group under, whether or not another
   account has one, answers `400` with `no group {id}`.
5. A library the account does not see, or one that does not exist, answers
   `409` with the current arrangement.

An accepted save answers `200` with the arrangement as it now reads: the next
revision, the ids given to new groups, and the libraries it did not place at
the end. A `400` or `409` stores nothing. Send the revision last read as
`base`, so that a save made from an older copy is refused rather than undoing
another device's.

`GET /api/library/status` lists `libraries` in the account's order, each
group's libraries in the group's place, and carries the same `items` as
`arrangement`, without the revision. OPDS and Configuration → Libraries keep
listing libraries by name.

`?group=G` narrows `GET /api/library/home`, `/api/library/series`,
`/api/library/series/{id}`, `/api/library/search` and
`POST /api/library/marks` as `?library=N` does, to the libraries of the
caller's group `G` that it sees, taken together: a series in two of them is
listed once. Sent with `?library=`, it answers `400` with
`` a list is narrowed by `library` or by `group`, not both ``. An id the
caller has no group under, whether or not another account has one, or a group
holding no library it sees, narrows to nothing: the lists come back empty, a
series page answers `404`, and a mark answers `409`. `/?group=G` and
`/series/{id}?group=G` are rendered on the server from the same narrowed
reads. With `?library=` too, with a group that narrows to nothing, or for a
series the group does not hold, the static app entry is served instead. See
the [shared JSON examples](../contracts/library-arrangement.json) for the
reads, saves and refusals.

## Behind a reverse proxy

```sh
taiyaku serve taiyaku.json --addr 127.0.0.1:8484 --trusted-proxy 10.0.0.0/8
```

Behind a reverse proxy, name the proxy so `X-Forwarded-For` is believed from
it and only from it — and so the session cookie carries `Secure`.

**The proxy must set both forwarded headers itself.** Naming it with
`--trusted-proxy` tells taiyaku to believe them, and a proxy that does not
write them forwards whatever the *client* sent under the same names:

```nginx
proxy_set_header Host              $http_host;
proxy_set_header X-Forwarded-Host  $http_host;
proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto $scheme;
```

Without the first two, nginx's default rewrites `Host` to the upstream and
taiyaku's CSRF check compares two different authorities — every login 403s.
They take `$http_host` because it keeps the port, as [Behind Nginx Proxy
Manager](#behind-nginx-proxy-manager) explains. With `--trusted-proxy` but no
`X-Forwarded-Host` of the proxy's own, a client can supply one. If TLS
terminates at the proxy and nothing is forwarded, use `--secure-cookies`
alone. The paired web renderer also needs the public scheme from the trusted
proxy. Without an unambiguous `X-Forwarded-Proto` it serves the static app.

### Behind Nginx Proxy Manager

**Behind Nginx Proxy Manager**, turn "Cache Assets" and "Block Common
Exploits" off. The first caches script and font files in a shared cache while
ignoring `Cache-Control`; the second refuses any query parameter whose value
starts with `/`. Put this in the host's Advanced tab, with `<nas>` replaced by
the host name or address Nginx Proxy Manager reaches the server by, and `55006`
by the first of the two port numbers under `ports` in your compose file:

```nginx
real_ip_header CF-Connecting-IP;

location / {
    proxy_pass http://<nas>:55006;
    proxy_http_version 1.1;
    proxy_set_header Host              $http_host;
    proxy_set_header X-Forwarded-Host  $http_host;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_read_timeout 300s;
    proxy_send_timeout 300s;
    proxy_buffering off;
}
```

Why the whole `location`, and not just the one header taiyaku needs:
- A `location /` in the Advanced tab replaces NPM's own, and that is the only
  way in. NPM's own location sets headers of its own, and nginx then ignores
  any `proxy_set_header` written at server level.
- `$http_host`, not `$host`, keeps the port. With `$host`, a proxy on a port
  other than 443 makes every login answer 403, because the browser's `Origin`
  carries the port and `Host` would not.
- `real_ip_header CF-Connecting-IP;` is for a name proxied through Cloudflare.
  NPM's default reads `X-Real-IP`, which Cloudflare does not send, so without
  the line taiyaku sees a Cloudflare address for every visitor and its login
  rate limiter keys them all together. With no Cloudflare in front, the line is
  harmless. It must sit **outside** the `location` block, as above: nginx
  applies its real-IP module once per request, at server level first, and NPM
  already sets `real_ip_header X-Real-IP` at http level, which the server
  inherits, so a line inside the location loses to an `X-Real-IP` header the
  visitor supplies. Run `docker exec <NPM's container> nginx -t` after saving
  (`NginxProxyManager` on this NAS; `docker ps` shows yours).

### Trusting the proxy

`TAIYAKU_TRUSTED_PROXY` names the address the proxy's connections arrive from,
as taiyaku sees it, so there is no value to copy from here. Start with it
empty, as in the compose block, which starts and trusts nobody (session
cookies are not marked `Secure` until it is set). Then:

1. Load the site once through the proxy, and read `docker logs taiyaku`. It
   prints a warning that a request carried `X-Forwarded-For` from an address,
   and that address is the proxy as taiyaku sees it (usually the Docker
   network's gateway, not NPM's own address).
2. Put that address in `TAIYAKU_TRUSTED_PROXY` and recreate the container.
3. Load the site again. The warning must not appear for the new requests. If a
   warning still names an address, that address is not covered by the value you
   set.

Taiyaku prints each of the two proxy warnings once per start, so after step 2
look for new lines, not old ones.

### First paint over TLS

For first paint over TLS, trust the immediate proxy as above (or use
`--trusted-proxy`). Have it set a single `X-Forwarded-Proto` to the verified
public scheme and preserve the verified public host and port under the
existing `Host`/`X-Forwarded-Host` policy, overwriting client-supplied
forwarded values. `--secure-cookies` alone still supports secure sessions
behind TLS termination and serves the static app entry: the cookie setting
does not tell the server the public scheme.

## Security headers

Taiyaku sends `Content-Security-Policy`, `X-Content-Type-Options`,
`Referrer-Policy` and `X-Frame-Options` with every answer, so a browser runs
only scripts and styles served from taiyaku's own address, and fonts from it
or inlined in its styles, and no other site can show it in a frame. It sends
no `Strict-Transport-Security`: TLS ends at the proxy, so HSTS is the proxy's
to send. The policy refuses an inline script, or one from another host, that
the proxy or Cloudflare adds to the page, but not one served under this host's
own address, and for some features, such as Zaraz, Cloudflare rewrites the
policy itself. So leave features that add or rewrite scripts, such as Rocket
Loader and Zaraz, off for this host.

## Updates and roll-back

Updates arrive through WUD watching `:latest` (labels `wud.watch=true`,
`wud.watch.digest=true`, `wud.trigger.include=docker.redeploy`). To roll back,
pin a `:sha-…` tag and remove the labels while it is pinned. A `:sha-…` pin
names the code, not one image: a refresh re-pushes the `sha-` tag of the
commit it built (main's tip when it started) with patched packages, so a pin
to the current tip can change under you. To freeze an image, pin its digest
instead (`image: forge.daveynet.xyz/davey/taiyaku@sha256:…`).

If a page opened during an update cannot load the web app, it shows
“taiyaku could not start”. Choose **Reload** to request the current page
again with the updated app.

### Rolling back across a migration

Rolling back across a database migration does not work by pinning alone: an
older image refuses a database a newer taiyaku has written ("written by a
newer taiyaku") and, under Docker, restarts in a loop. Go back across a
migration by restoring the backup the server took before it. An open that
migrates first writes `backups/library-<stamp>-before-v<N>.db` beside the
database, where `N` is the version it migrated to, and refuses to migrate if
that backup fails. The file holds the database as it stood, so an image whose
schema version is below `N`, and at least the version the file holds, can open
it. An open that makes or migrates haiyaku's character tables while taiyaku's
own schema has nothing to migrate (a new library file takes none) writes
`backups/library-<stamp>-before-haiyaku-v<N>.db` instead, `N` being haiyaku's
schema version, and if that backup fails it opens with character cards off
rather than refusing. `--keep` never deletes either kind; delete them by hand.
To restore one of either kind:

1. Pin an image that can open it, as above, and stop the container.
2. In `/mnt/user/appdata/taiyaku/config/taiyaku/`, where the compose block's
   `/config` mapping puts `library.db` and `backups/`, move `library.db`, and
   any `library.db-wal` and `library.db-shm`, aside. The `-wal` goes because
   one left beside a restored file can be applied over it.
3. Move the chosen `backups/library-<stamp>-before-v<N>.db` (or
   `-before-haiyaku-v<N>.db`) in as `library.db`, and run
   `chown 99:100 library.db`, the account the container runs as.
4. Recreate the container on the pinned image (Compose Up, or
   `docker compose up -d`): a plain `docker start` runs the image it was
   created from.

A migration that fails also restarts the container in a loop, and each start
tries it again; a start takes no new backup while the database file and its
`-wal` are unchanged since the newest `-before-v<N>` backup and that backup
opens at the database's version, so the loop does not fill the disk with
copies of one database. Unchanged is judged by the later of each file's
modification and change times: a write or a `chmod` after the backup makes the
next start back up again, and so does a restore by `mv` where the filesystem
sets the change time on a rename, since a move keeps the modification time. A
haiyaku migration that fails restarts nothing, since the server opens with
character cards off; each start tries it again, and takes its
`-before-haiyaku-v<N>` backup by the same rule.

## Which build is running

The label at the sidebar's foot names the build that is running: the first
seven characters of its commit, the same seven CI tags the image with as
`:sha-<7>`. A `cargo build` in a clone asks git for HEAD itself, and marks it
with a `*` (`abc1234*`, which About spells out as "with uncommitted changes")
when tracked files differ from it; untracked files do not count. It asks again
when HEAD moves or git's index changes (a commit, a checkout, a stage), or
when a crate's `src` or `Cargo.toml`, or the workspace's `Cargo.toml` or
`Cargo.lock`, changes; not on every build. So an edit anywhere else (under
`web/`, `docs/` or a crate's `tests/`, say) can carry no `*` until then, and
an edit undone can keep its `*`. Where git is missing, refuses the repository,
or there was no repository yet, none of git's state is watched, so once git
can answer, the label reads "unknown build" until one of those Rust files
changes.

`TAIYAKU_COMMIT`, as the full 40-character lowercase hash, wins over git and
is never marked; anything else in it is ignored. Where neither gives a commit,
the label reads "unknown build". An image build needs `TAIYAKU_COMMIT`,
because `.git` is not in the image's build context, and CI builds the image
with the commit passed in. These commands pass the commit explicitly; the
`cargo build` form names HEAD as a plain build does, but a commit passed in is
never marked, so it drops the `*` from a changed tree:

```sh
docker buildx build --build-arg TAIYAKU_COMMIT=$(git rev-parse HEAD) -t taiyaku .
TAIYAKU_COMMIT=$(git rev-parse HEAD) cargo build --release -p taiyaku-cli
```

On a buildx builder with the `docker-container` driver, give the first command
`--load` too, or its result stays in the builder's cache and never reaches the
local image store.
