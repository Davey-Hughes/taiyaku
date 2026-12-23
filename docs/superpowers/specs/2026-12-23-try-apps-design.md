# Try apps: one coloured test app per lane, beside the regular one

Date: 2026-12-23. Status: approved by the owner in conversation.

## Why

Lanes (sessions that each work on a branch) install their builds on the owner's
iPad over the app the owner reads with. The regular app then runs whichever
branch came last, a lane's try ends when the next lane installs, and two
branches with different database migrations would change the real library's
database in turn.

## Goals

- The regular app only ever gets `main`. A later App Store app is as safe.
- A lane installs its build as a separate app, told apart at a glance: another
  colour than the regular red in the icon and in the app, and another name.
- Several lanes can have an app installed at once, each in its own colour.
- A colour's sources, sign-ins and downloads outlive the lane that used it.

## Not goals

- No copying of the regular app's library into a try app.
- No separation on the server. A try app signed in to an account syncs reading
  progress to it, and so to the regular app. Trying with a separate account
  avoids that.
- No change to how the regular app looks, and nothing of the try colours in it.

It fails if a lane's build reaches the regular app, if one lane's install
replaces another's without a word, or if the regular app is built in a try
colour.

## Constraints

- A free Apple account allows three apps on a device: the regular one and two
  try apps. A paid account lifts that, so the number is a setting.
- Its profiles last 7 days, for try apps too.
- The team, the device and the regular app's bundle ID belong to one person and
  are never committed.

## Design

`scripts/try-app.mjs [name] [--main] [--fresh] [--build-only] [--status] [--release]`

- **Name.** The branch, by the rule of `scripts/try-server.mjs`.
- **Settings.** Team, device, the regular bundle ID and the number of try apps
  are read from `${XDG_CONFIG_HOME:-~/.config}/taiyaku/try-app.json`.
- **Colours.** Blue, teal, violet, green, in that order. The first two are in use
  while the limit is two. The table is in the script alone: it hands the app its
  colours, so a new one needs no change to the app.
- **Claims.** A lane gets the first free colour and keeps it over later
  installs, until `--release` or until its worktree is gone. With none free the
  script stops and names the holders. Claims are kept under
  `${XDG_STATE_HOME:-~/.local/state}/taiyaku/`, behind a lock, since lanes run at
  the same time.
- **The app.** Bundle ID `<regular>.<colour>`, name "Taiyaku Blue". Every icon in
  the picker, the app's accent and the reader's accent take the colour, and
  Settings → About names the lane. A try app does not claim `taiyaku://` links,
  which would otherwise open in either app; its own QR scanner still works.
- **`--main`.** The only way the script installs the regular app. It fetches, and
  builds `origin/main` in a checkout of its own, never the lane's worktree.
- **Migrations.** The script records the database migrations of the build it
  installed in each colour. If the next build lacks one of them, it stops and
  asks for `--fresh`, which removes that try app and its data first.
- **Icons.** `inject-build-info.sh` stops an Xcode build whose icons, by the colour
  of their last finished render, are not those of the app it builds.
- **Before an install** it reads the built app's bundle ID, name, links, colour
  and commit, and refuses one that is not what was asked for.
- **The device.** One run at a time, `--main` too, installs on it: a lock by its ID, beside
  the claims, is held from before an uninstall until the install is recorded.

## Limits

- Nothing stops an `xcodebuild` typed by hand with the regular bundle ID.
  `AGENTS.md` says to use the script.
- A branch from before this change has no script and no colours until it is
  rebased.

## Approaches

1. **A fixed set of colours that lanes borrow (chosen).** Fits the limit of
   three, and each colour is set up once.
2. **An app per lane.** Names itself, but meets the limit at the third lane, and
   every new app starts empty.
3. **One try app.** The least to build, but lanes replace each other's builds,
   which is today's problem in another app.

## Left to the builder

The colour values, how the icons are recoloured without a try colour staying
behind for a regular build, the format of the claims, and the wording of
messages.
