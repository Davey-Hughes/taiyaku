# Running it on a server

> **Note:** These setup instructions are being rewritten.

`ghcr.io/davey-hughes/taiyaku` is the server and the web app it serves, in one
image. It runs on x86-64 (amd64) machines only. The server listens on port 8484
and runs as uid 99, gid 100, Unraid's `nobody:users`; [Running as another
account](#running-as-another-account) changes that. To build the image yourself,
see [Building the image from a clone](#building-the-image-from-a-clone).

## First start

You need Docker with Compose v2.

1. In a new directory, save this as `compose.yaml`, with
   `/path/to/your/library` replaced by the directory your files are under:

   ```yaml
   services:
     taiyaku:
       image: ghcr.io/davey-hughes/taiyaku:latest
       container_name: taiyaku
       restart: unless-stopped
       ports:
         - "8484:8484"
       environment:
         TAIYAKU_TRUSTED_PROXY: ""   # empty trusts nobody; see "Behind a reverse proxy"
       volumes:
         - ./config:/config
         - ./cache:/cache
         - /path/to/your/library:/media
   ```

2. Beside it, make the two directories the server writes to, and give them to
   the account it runs as:

   ```sh
   mkdir config cache
   sudo chown 99:100 config cache
   ```

   Docker makes a missing directory itself, owned by root, and the server cannot
   write to that. With such a `config` the container exits with a permission
   error and restarts in a loop. With such a `cache` it warns and keeps serving,
   but draws every cover and page again each time.

   The same account needs to read your library. It need not write there: see [What
   it writes to your library](#what-it-writes-to-your-library).

3. Start it:

   ```sh
   docker compose up -d
   ```

   If there is no release yet, or the pull is refused, [build the image from a
   clone](#building-the-image-from-a-clone) instead.

4. Give the first account a password, with the name you want to sign in as in
   place of `<name>`. It asks for the password twice:

   ```sh
   docker exec -it taiyaku taiyaku library user promote <name>
   ```

   Nobody can sign in before this. The account is an administrator, and
   [Accounts and access](accounts.md) covers adding others.

5. Open `http://<host>:8484`, where `<host>` is the server's name or address,
   and sign in.

6. Make your libraries on Configuration → Libraries. Each is made from a name and
   one directory, picked in a browser that starts at `/media`. More directories
   are added on the library's page with Add directory…. How directories combine,
   and when each is scanned, are in [Libraries and scanning](libraries.md):
   [copies and spares](libraries.md#copies-and-spares) and [scan
   schedules](libraries.md#scan-schedules).

If the page does not open, `docker logs taiyaku` says why. To reach the server
from outside your network, put it [behind a reverse
proxy](#behind-a-reverse-proxy) with TLS: port 8484 is plain HTTP.

## What each mapping holds

| Container | What | Back it up? |
| --- | --- | --- |
| `/config` | `taiyaku/library.db`, `taiyaku/library.db.custom-covers/` and `taiyaku/backups/`: accounts, reading positions, notes, corrections and uploaded covers; and `taiyaku/dictionaries/`, which can be made again | yes: it is the only copy ([Backups and restoring](backups.md)) |
| `/cache` | covers, tiles and reading-size pages, swept daily to a 10 GiB cap by default | no: all of it is made again when needed |
| `/media` | the directory your libraries' directories are in | it is your library |

Looking up words in books needs a dictionary for each language, which the image
does not include: see [Dictionaries](dictionaries.md).

## Running as another account

To run as the account that owns your library, add `user:` to the service, with
the numbers `id -u` and `id -g` print for it:

```yaml
    user: "1000:1000"
```

Give that account `config` and `cache` with everything in them, then recreate
the container:

```sh
docker compose down
sudo chown -R 1000:1000 config cache
docker compose up -d
```

A database left to the old account makes the server start read-only: sign-ins
fail, and `docker logs taiyaku` says `attempt to write a readonly database`.
Where this page says the account the container runs as, it is the one you set
here.

## Choosing and scanning directories

### Which directories the browser lists

The browser lists what is under the directories in `TAIYAKU_DIRS`, which the
image sets to `/media`, and nothing outside them. It is a `:`-separated list,
because a directory's path can hold a space or a comma. `taiyaku serve --dirs
DIR`, repeatable, sets the same list on the command line and wins over the
variable.

The image does not create `/media`, so a container that maps nothing there
browses nothing, and `serve` prints each path it was given that is not a
directory. A `TAIYAKU_DIRS` that is set and empty replaces the image's default
and lists nothing. A relative directory is taken from the one the server runs
in.

### Scanning from the host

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
store, inside the server's container with `docker exec` or on the host itself:
the store is a SQLite database in WAL mode, which cannot be shared across
hosts.

What `--library` does, with and without it, is in [Scanning a
directory](libraries.md#scanning-a-directory).

## What it writes to your library

The server writes in your library's directories only for these:

- **A small file that it removes at once**, `.taiyaku-watch-probe-` and a number,
  when you add a directory and at each scan from the host. It shows whether the
  directory reports changes to the server. Where the account may not write there,
  or the mapping is read-only, the directory's page says `probe failed` beside
  `watch`, and a scan from the host prints `watch probe failed`. Neither is a
  fault: the directory is scanned all the same, on the same
  [schedule](libraries.md#scan-schedules).
- **Hand corrections**, for a directory that keeps them [beside the
  files](#hand-corrections-beside-the-files), and for a work you imported from a
  `taiyaku.json`, whose corrections go into that file.
- **ComicInfo.xml in archives**, for an account allowed to write it, once it
  confirms the work's files. A rewritten archive keeps its mode, and its owner
  and group where the server's own account is allowed to set them.

So a library mapped read-only, as `/path/to/your/library:/media:ro`, scans and
reads like any other. It loses the last two: a hand correction stays in the
database alone, or, for a work imported from a `taiyaku.json`, cannot be saved,
and no ComicInfo.xml is written.

## Hand corrections beside the files

A root with `keeps_documents` turned on (it is off by default) writes hand
corrections beside it, in `.taiyaku/`, and for that its directory must be
writable by the account the container runs as; when it is not, they stay in the
database and the save answers `persisted: false`.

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
inaccessible target. A [demo's visitor](#a-demo-anyone-can-open) can use 32
writer UUIDs: a 33rd is answered `403`, and the 32 go on working. Fetch GET
after the queue drains to learn the canonical values and revisions.

`GET /api/works/{slug}` carries the direction the account reads that book in, on
a `200` and on a `304`:

```
taiyaku-reading-direction: ltr; series=42
taiyaku-reading-direction: rtl
```

`series` is the series the book is in, the target a client writes to when the
reader turns the book the other way. Without it, the target is the work. The
server takes the first of these that decides:

1. The series' own choice or, for a book in no series, the book's own.
2. The choice of the libraries that hold the series, or the book in no series.
   Only libraries the account was granted count. If two of them disagree,
   neither counts.
3. The document's own `work.reading`, where it is `ltr`: a scanned work of PDFs
   alone, unless each declares right to left, or a sidecar that says so.
4. The account's global choice.
5. Right to left.

The document and its `ETag` do not change with a choice. If the choices can't be
read, the server logs it and answers `200` with the document and no header, even
where `If-None-Match` matches: after a `304` a browser would keep the header it
stored, which can be another account's. A client that gets no header, as from an
older server, uses the document's `work.reading`.

These preferences leave the catalog's reading direction and reading progress
untouched. See the [shared JSON examples](../contracts/reading-direction.json)
for the snapshot, writes, header values and rejected inputs.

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

`GET /api/library/home` and the Home data embedded in the page can include
`lastReadAt` on a started work in `continuing`. It is the reader's latest
saved progress time across the work's editions, in UTC to the second
(for example `2026-08-19T00:00:00Z`). The time can come from an edition outside
the view or one since retired. Imported progress counts when its saved time
includes a valid calendar date and time of day. The separator can be `T`,
`t` or SQLite whitespace, including more than one space. The legacy format
without a recorded time is dated at import.

The key is absent when no valid date and time was saved, on unread suggestions,
and on the `added` and `read` lists. Older servers also omit it. The server
keeps its order and limit of 20 Continue cards. New pages can move a work up
without changing its reading time.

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

## Checking queued read and unread marks

A client replaying marks saved offline can include `expected` in
`POST /api/library/marks` to protect changes made on another device.

```json
{
  "action": "unread",
  "works": [42],
  "series": [],
  "expected": [
    { "work": 42, "slug": "moon", "cleared": null, "saves": { "en": "save1" } }
  ]
}
```

Supply each work once, with exactly one matching expectation. Use an
empty `series` list. Keep the state the reader knew when choosing the
mark: the work's slug from the catalog, and each edition's save ID and
the prior clear ID from `GET /api/works/{slug}/progress`. Send an empty
`saves` object when no positions were returned and `cleared: null` when
there was no prior clear. If a saved position has no ID, the client
cannot safely replay it.

The server compares each slug, save set and clear ID in the write
transaction. A changed or unavailable work, even one superseded by a
newer save during the request, refuses the whole selection with `409`.
For `read`, the server also returns `409` if it cannot verify the ending.
Ask the reader to review the change before sending a different snapshot.
If a position is outside the reader's current view or its edition is gone,
the progress response can omit it while it still exists in the store.
Refreshing alone cannot make that snapshot complete.
Invalid selections return `400`. Malformed expectations, including repeated
edition names in `saves`, return `422` without changing progress.

Treat a queued mark as acknowledged only if the server returns `204` with
`Taiyaku-Checked: 1` and, for `unread`, the shared `Taiyaku-Clear` ID.
If the reply was lost, read the current progress again. Even if it matches
the requested mark, the read cannot tell you which request changed it.
A repeated POST can return `409` if the first request changed the snapshot
or another device did.
Omitting `expected` preserves the ordinary mark behavior. Never retry a
queued mark without its checks when an older server rejects the field.

## Behind a reverse proxy

Any reverse proxy will do, set up in two steps:

1. **The proxy sends on what the browser asked for.** It passes on the host name
   and port, which taiyaku compares with the page a request came from: where
   they differ, every sign-in answers 403. And it sets `X-Forwarded-For`,
   `X-Forwarded-Proto` and `X-Forwarded-Host` itself, rather than passing on
   what a visitor sent under those names.
2. **You tell taiyaku the proxy's address**, as [Trusting the
   proxy](#trusting-the-proxy) shows. Taiyaku believes those headers from that
   address alone. They tell it each visitor's address, and that the session
   cookie should be marked `Secure`.

In nginx, these lines go in the `location` whose `proxy_pass` leads to taiyaku:

```nginx
proxy_set_header Host              $http_host;
proxy_set_header X-Forwarded-Host  $http_host;
proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto $scheme;
client_max_body_size 16m;
```

Without the first two, nginx's default rewrites `Host` to the upstream and every
sign-in answers 403. They take `$http_host`, not `$host`, because it keeps the
port: with `$host`, a proxy on a port other than 443 has the same result, since
the browser's `Origin` carries the port and `Host` would not. If you name the
proxy to taiyaku and it sets no `X-Forwarded-Host` of its own, a visitor can
supply one. The last line lets through a custom cover of up to 16 MiB, the largest
upload taiyaku takes: nginx's own limit is 1 MiB, and it answers 413 above that.

In Caddy, `reverse_proxy <host>:8484` is enough: it passes the host on and sets
the three headers by default.

If the proxy ends TLS and forwards none of the `X-Forwarded` headers,
`--secure-cookies` marks the cookie `Secure` without a proxy being named. It has no
variable, so add it to the service as a `command:`. That replaces the image's own
arguments, so it repeats them:

```yaml
    command: ["serve", "--addr", "0.0.0.0:8484", "--web", "/app/web", "--secure-cookies"]
```

### Trusting the proxy

`TAIYAKU_TRUSTED_PROXY` names the address the proxy's connections arrive from,
as taiyaku sees it. That is often not the address you know the proxy by: one
that reaches the container through its published port usually arrives from the
Docker network's gateway. So start with it empty, as in the compose file, which
trusts nobody (session cookies are not marked `Secure` until it is set). Then:

1. Load the site once through the proxy, and read `docker logs taiyaku`. It
   prints a warning that a request carried `X-Forwarded-For` from an address,
   and that address is the proxy as taiyaku sees it.
2. Put that address in `TAIYAKU_TRUSTED_PROXY` and run `docker compose up -d`,
   which recreates the container.
3. Load the site again. The warning must not appear for the new requests. If a
   warning still names an address, that address is not covered by the value you
   set.

Taiyaku prints each of the two proxy warnings once per start, so after step 2
look for new lines, not old ones.

From then on, sign in at the proxy's `https` address. A browser does not keep a
`Secure` cookie from plain `http://<host>:8484`, so signing in there no longer
works.

The value can also be a range, such as `10.0.0.0/8`, or several of either
separated by commas. On the command line, `--trusted-proxy`, repeatable, sets
the same and wins over the variable:

```sh
taiyaku serve --addr 127.0.0.1:8484 --trusted-proxy 127.0.0.1
```

### Nginx Proxy Manager

Turn "Cache Assets" and "Block Common Exploits" off for the host. The first
caches script and font files in a shared cache while ignoring `Cache-Control`;
the second refuses any query parameter whose value starts with `/`. Put this in
the host's Advanced tab, with `<host>` replaced by the name or address Nginx
Proxy Manager reaches the server by, and `8484` by the first of the two port
numbers under `ports` in your compose file if you changed it:

```nginx
# For a name proxied through Cloudflare, and no other, uncomment the next line.
# real_ip_header CF-Connecting-IP;

location / {
    proxy_pass http://<host>:8484;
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

- **It is the whole `location`**, and not just the headers, because a
  `location /` in the Advanced tab replaces Nginx Proxy Manager's own, and that is
  the only way in. Its own location sets headers of its own, and nginx then
  ignores any `proxy_set_header` written at server level.
- **The Cloudflare line** takes the visitor's address from the header Cloudflare
  sends it in. Nginx Proxy Manager reads `X-Real-IP`, which Cloudflare does not
  send, so without the line taiyaku sees a Cloudflare address for every visitor,
  and its sign-in rate limit counts them all together. Leave it commented out
  for any other name: nothing there sets `CF-Connecting-IP`, so a visitor
  arriving from an address Nginx Proxy Manager trusts, as it does every private
  one, could send it and choose the address taiyaku sees.
- **That line must sit outside the `location`**, as above. Nginx settles the
  visitor's address once per request, at server level first, and the server
  inherits `real_ip_header X-Real-IP` from Nginx Proxy Manager's own
  configuration, so a line inside the `location` comes too late.

After saving, `docker exec <its container> nginx -t` checks the configuration.

### First paint over TLS

For [first paint](#server-rendered-first-paint) over TLS, trust the immediate
proxy as above. Have it set a single `X-Forwarded-Proto` to the public scheme and
pass on the public host and port in `Host` and `X-Forwarded-Host`, overwriting
what a visitor sent. Without an unambiguous `X-Forwarded-Proto`, taiyaku serves
the static app entry. `--secure-cookies` alone still supports secure sessions
behind TLS termination and serves the static app entry: the cookie setting
does not tell the server the public scheme.

## A demo anyone can open

`taiyaku serve --demo` lets anyone who can reach the server read every library
on it, without an account from you. Turn it on only where everything the server
holds may be read by anyone: the sign-in page calls it a small library of
public-domain books, comics and manga, whatever the server holds. It is off by
default and has no variable, so in the container add it to the service as a
`command:`, after the image's own arguments:

```yaml
    command: ["serve", "--addr", "0.0.0.0:8484", "--web", "/app/web", "--demo"]
```

The sign-in page then has one button. **Start reading** makes a temporary
account for that browser and signs it in. The accounts guide says [what a visitor
can do](accounts.md#demo-visitors) and when the account is deleted. A visitor's
reader starts in Compare editions, and keeps any layout they choose instead.
Everything but the sign-in page still needs an account, a visitor's or an
ordinary one.

To sign in with your own name and password, open the demo's address followed by
`/?sign-in`, and bookmark it. The address is no secret: anyone may open the form,
and the password guards the account. In a browser with a visit open it shows the
library instead, so sign out of the visit first. On a demo, an ordinary account
[cannot change its password or sign others out](accounts.md#ordinary-accounts-on-a-demo).

- **At most 10 visits start from one address in 15 minutes**, an IPv6 client's
  /64 counting as one address, and at most 500 visitors exist at a time, a tenth
  of them (never fewer than 10) from one address.
- **When there is no room, a newcomer takes an idle visitor's place**: the longest
  idle from their own address, or, where the demo is full and their address has no
  visitor, the longest idle of all. Nobody active in the last 15 minutes is
  replaced, and since a use is recorded only every 15 minutes, it can take 30 for
  a place to be free. Where nobody can be replaced, and past the 10 visits, the
  page says "The demo is busy. Try again later."
- **`TAIYAKU_DEMO_VISITORS` sets another number than 500**, a whole number above
  0, and `--demo-visitors` wins over it. A number below the visitors already there
  deletes nobody by itself: until enough have gone, a new one comes only in an idle
  one's place. An empty variable counts as none. Any other value that is not a
  whole number above 0 stops the start, with or without `--demo`, unless
  `--demo-visitors` is given; a valid one changes nothing without `--demo`. In the
  container it goes under the service's `environment:`:

  ```yaml
      environment:
        TAIYAKU_DEMO_VISITORS: "200"
  ```

- **`TAIYAKU_DEMO_PRIVACY_URL` links your privacy policy** under **Start
  reading**, to be read before an account is made, and `--demo-privacy-url` wins
  over it. Without either there is no link. It takes a web address that starts
  with `http://` or `https://`. An empty variable counts as none, and any other
  value stops the start, with or without `--demo`, unless `--demo-privacy-url` is
  given; a valid one changes nothing without `--demo`.

- **Behind a proxy, the address limit needs two things**: the proxy sends
  `X-Forwarded-For`, and taiyaku is told the proxy's address. [Behind a reverse
  proxy](#behind-a-reverse-proxy) has both steps. If either is missing,
  every visitor counts as one address: the eleventh in 15 minutes is refused, and
  all of them share that one address's tenth of the places.
- **Behind Cloudflare, the proxy must also pass on the address Cloudflare gives**,
  as the Cloudflare line under [Nginx Proxy Manager](#nginx-proxy-manager) does.
  Without it, visitors share Cloudflare's addresses, and so their limits.

To end the demo, start the server without `--demo`. Nobody new is let in, and
each visitor already there is signed out: a browser that was reading goes back to
the demo's sign-in page at its next request, and from there to the ordinary one
once the server has answered that the demo is over. On a sign-in page left open
since the demo, **Start reading** says "The demo has ended.", and a reload shows
the ordinary page. Their accounts are [deleted when they would have
been](accounts.md#demo-visitors), and until then `--demo` turned on again lets
them back in to what they had, but for the notes their browser had not saved when
it was signed out.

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

## Updating and rolling back

```sh
docker compose pull
docker compose up -d
```

`:latest` is the newest release. To choose a version yourself, name it in the
compose file's `image:` instead, and change it when you want another:

| Tag | What it follows |
| --- | --- |
| `:latest` | the newest release |
| `:X.Y`, such as `:1.2` | the newest patch of that version |
| `:X.Y.Z`, such as `:1.2.3` | that release alone |

A release put out for trying before it is final, such as `:1.2.3-rc1`, has that
tag alone. The releases are the repository's
[tags](https://github.com/Davey-Hughes/taiyaku/tags), without the `v`.

Each release is built with Debian's packages as they are that day, and nothing
rebuilds it afterwards, so Debian's security patches reach you with the next
release and not between two.

To roll back, name the version you had and run `docker compose up -d`. Across a
database migration there is [more to
do](#rolling-back-across-a-migration).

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
it.

The database also holds the tables behind character cards, which tell a reader
who a name in a book is. They belong to
[haiyaku](https://crates.io/crates/haiyaku), which reads characters out of books,
and have a schema version of their own. Taiyaku fills in none of them itself, so
in a new library they are empty and no card shows. An open that makes or
migrates those tables while taiyaku's own schema has nothing to migrate (a new
library file takes none) writes
`backups/library-<stamp>-before-haiyaku-v<N>.db` instead, `N` being haiyaku's
schema version, and if that backup fails it opens with character cards off
rather than refusing.

`library backup --keep` never deletes either kind; delete them by hand. To
restore one of either kind:

1. Pin an image that can open it, as above, and stop the container.
2. In `config/taiyaku/` beside your compose file, where its `/config` mapping
   puts `library.db` and `backups/`, move `library.db`, and any
   `library.db-wal` and `library.db-shm`, aside. The `-wal` goes because one
   left beside a restored file can be applied over it.
3. Move the chosen `backups/library-<stamp>-before-v<N>.db` (or
   `-before-haiyaku-v<N>.db`) in as `library.db`, and give it to the account the
   container runs as: `sudo chown 99:100 library.db`, unless you set `user:`.
4. Run `docker compose up -d`, which recreates the container on the pinned
   image: a plain `docker start` runs the image it was created from.

A migration that fails also restarts the container in a loop, and each start
tries it again; a start takes no new backup while the database file and its
`-wal` are unchanged since the newest `-before-v<N>` backup and that backup
opens at the database's version, so the loop does not fill the disk with
copies of one database. Unchanged is judged by the later of each file's
modification and change times: a write or a `chmod` after the backup makes the
next start back up again, and so does a restore by `mv` where the filesystem
sets the change time on a rename, since a move keeps the modification time. A
migration of the character-card tables that fails restarts nothing, since the
server opens with character cards off; each start tries it again, and takes its
`-before-haiyaku-v<N>` backup by the same rule.

## Which build is running

`docker exec taiyaku taiyaku --help` prints the release's version on its first
line, or `0.0.0` for a build that is no release. The label at the sidebar's foot
names the build that is running by the first seven characters of its commit.

A `cargo build` in a clone asks git for HEAD itself, and marks it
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
is never marked; anything else in it is ignored. So this names HEAD as a plain
build does, but drops the `*` from a changed tree:

```sh
TAIYAKU_COMMIT=$(git rev-parse HEAD) cargo build --release -p taiyaku-cli
```

Where neither gives a commit, the label reads "unknown build".

## Building the image from a clone

```sh
git clone https://github.com/Davey-Hughes/taiyaku.git
cd taiyaku
docker buildx build --load --build-arg TAIYAKU_COMMIT=$(git rev-parse HEAD) -t taiyaku .
```

Then put `image: taiyaku` in the compose file and run `docker compose up -d`. It
builds on x86-64 only. The build argument names the commit in the label above,
because the image's build cannot see `.git`. `--load` puts the image in the local
store on a builder that would otherwise leave it in its own cache, one with the
`docker-container` driver, and changes nothing on the default one.
