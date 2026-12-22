# Try servers: one signed-in, labelled server per branch

Date: 2026-12-21. Status: approved by the owner in conversation.

## Why

Several sessions serve a branch at once for the owner to try, each on its own
port of one tailnet hostname. Browsers share cookies across the ports of a
host, so signing in to one server signs the others out. Every server also asks
for a password, and nothing on screen says which branch a tab is showing.

## Goals

- One command serves a worktree on a copy of a library, reachable over the
  tailnet and on this machine.
- No sign-in by default, and no server can end another's session.
- The tab and the build's label name the branch.

## Not goals

- No change to `taiyaku serve`. Spec A2 §9 refuses a `--no-auth` flag and a
  dev bypass, and that stands: the sign-in happens in a script that is never
  part of the image.
- No hostname per server. Tailscale Services would give one, but the machine
  would have to become a tagged device and each service be defined in the
  admin console.
- No watching or hot reload. Run the command again after a change.

It fails if it writes to the library it copied from, leaves a tailnet port
behind when it stops, or changes a build that is not a try server's.

## Design

`scripts/try-server.mjs [name] [--db FILE] [--fresh] [--login] [-- <serve flags>]`

- **Name.** The branch by default, lower case, with every other run of
  characters turned into `-`. A detached HEAD needs a name given.
- **Copy.** The library named by `--db` or `TAIYAKU_TRY_DB` is copied, never
  opened, with its custom covers, into
  `${XDG_CACHE_HOME:-~/.cache}/taiyaku-try/<name>/`, beside the binary, the web
  build and the page cache. The copy is kept between runs, so what was tried is
  still there; `--fresh` takes a new one. In a new copy every directory is
  paused, none keeps documents, and no account may stamp files. What is done in
  a try server can still write to the real files, in the ways `web/README.md`
  lists.
- **Account.** The copy's first administrator, with the password `pw`.
- **Proxy.** The browser reaches a small proxy, and the proxy reaches `serve`
  on a private loopback port. It replaces the browser's `taiyaku_session` with
  a session of its own and drops that cookie from the answer. A request with an
  `Authorization` header, and its answer, pass through as they came. A 401 to
  its own session makes it sign in again, so signing out lasts until the next
  load.
- **Who may ask.** The proxy listens on loopback and answers only the tailnet
  name, `localhost` and `127.0.0.1`, each with its port; any other `Host` gets
  403. Without that, a page that rebinds its own name to loopback would be
  signed in. Any device on the tailnet is signed in to the copy, which the owner
  accepts.
- **Origin.** The proxy sets `X-Forwarded-Host` and `X-Forwarded-Proto`, and
  `serve` trusts loopback as a proxy, so it knows its public origin is https.
  The server-rendered first page needs that: it is skipped when the display
  cookie's origin is not the server's.
- **Tailnet.** `tailscale serve` publishes the proxy's port under the same
  number, and the script removes it on exit. With no working `tailscale` it
  says so and serves this machine only.
- **Port.** Picked from the name in 4500–4899, then the next free one, so a
  name keeps its address while nothing else takes it.
- **`--login`.** The proxy leaves every cookie alone, for trying sign-in,
  sign-out and other accounts. Two of these open at once do clash.
- **Label.** The web build reads `VITE_TAIYAKU_TRY`. Set, the tab reads
  `[library-groups] Library — taiyaku`, the name first because a narrow tab
  cuts the end, and the build's label reads `library-groups · 05e8021`. Unset,
  both read as they do now. A long name may wrap the label.

## Limits

- The `taiyaku_display` cookie is still shared, so a load after visiting
  another server can skip the server-rendered page. Try that with one open.
- A branch from before this change has neither the command nor the label until
  it is rebased.

## Approaches

1. **A proxy that holds the session (chosen).** Works for any commit's server
   and leaves the product's sign-in alone.
2. **A cookie name per server.** Ends the clash but not the sign-in, and adds a
   flag to `serve` that only development needs.
3. **A hostname per server.** `<name>.localhost` keeps cookies apart in Firefox
   and Chromium (measured), but reaches this machine only.

## Left to the builder

Wording of messages, and how the copy's binary and build are laid out in its
directory, except that the renderer must be `<web dir>-renderer` beside the web
directory, where `serve` looks for it.
