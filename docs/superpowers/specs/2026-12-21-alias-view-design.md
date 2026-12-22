# Reading the real library through an alias view

Date: 2026-12-21. Status: approved by the owner, 2026-12-21.

## Why

The match experiment's committed data names library paths: the manifest, the
chapter, volume and print member lists, the NAS sample and the O340 members.
Those paths use aliases for some directory and file names, while the library
on disk keeps its own names. A run pointed at the library itself misses every
aliased path. Some runs
say so; others go on with what they found. `fingerprint_and_lookup` fails
only when no member could be read, so a run over the unaliased library would
fingerprint 1,802 of 1,905 members and record the result as a measurement.

Neither side can change to match the other: the library keeps its own names,
and the data keeps its aliases.

## Goals

- A run reads the library under the committed, aliased paths, with no name
  the map replaces in the repository and none in what the run writes.
- A run pointed at anything but such a view refuses before it reads, and says
  why.
- Nothing changes for CI and the ordinary tests: they set none of these
  variables.

## Non-goals

- Names inside members (archive entries, page file names) stay unaliased. They
  never meet committed data. A run writes one only into an error text, so a
  run's output is read before it is committed, as now.
- Pack cuts' held-out run. It reads a store, not the library, and its code is
  frozen, so it uses an aliased copy of its store instead (the owner's yes,
  2026-12-21; recorded in that lane).
- Re-running the closed held-out runs. Their freezes refuse on main already.

## Anti-goals

- Local configuration (the alias table, the names it replaces, a home path)
  committed in code, tests, docs or a run's output.
- A view that maps a name differently from the committed paths, so that a run
  silently reads the wrong file or misses one.

## Approaches

1. **An alias layer in the code.** A variable names the local table; every
   path read from disk is aliased, and every committed path is mapped back
   before a file is opened. That is 14 joins and 5 walks, and 49 functions
   take the library's path. It can't serve Pack cuts' frozen run.
2. **A view, nothing else.** A directory of links with aliased names stands
   in for the library. No code changes, but a run pointed at the library
   itself still goes on with a partial set.
3. **A view and a guard (chosen by the owner, 2026-12-21).** As 2, plus a
   small change that makes a run refuse a root that is not a view.

## Design

### The view

A directory whose tree is the library's with each name aliased. Where a
directory holds no aliased name at any depth, the view has one link to it;
otherwise the view has a real directory and goes on inside it. Every file is
a link. Links are absolute, so a view is built on the machine that runs.

The experiment's walks and opens follow links (`is_dir`, `read_dir` and
`taiyaku_read` all resolve them), and they skip names that start with a dot.
The fingerprint cache is keyed by content, so it hits or misses through a
view exactly as it does on the library.

### The builder (in the repository)

`match_experiment/alias_view.rs`, run as a test like the experiment's runs:

- `TAIYAKU_ALIAS_MAP`: the local map, a tab-separated file of `find` and
  `replace`, one pair a line; `#` starts a comment line.
- `TAIYAKU_ALIAS_SOURCE`: the library's root.
- `TAIYAKU_ALIAS_VIEW`: where the view goes. It must not exist yet; the
  builder never deletes or overwrites.

Names are aliased by the rule the committed paths follow: exact case, one scan
from the left, and at each place the longest find that matches. The builder
applies this to each name on its own. Two names that alias to one refuse the
build. Unit tests pin the rule on invented names, including overlapping finds;
no test or fixture uses a name from the local table.

When the tree is built, the builder checks every path the committed data
names (the manifest, the three member lists, the print rows, the NAS sample,
the O340 members) and prints how many are present and each one that is
missing. Only then does it write the marker, `.taiyaku-alias-view`, at the
view's root, with the map's sha256 and the counts. A half-built view has no
marker.

### The guard

`TAIYAKU_MATCH_LIBRARY`, `TAIYAKU_MATCH_NAS_ROOT` and `TAIYAKU_O340_LIBRARY`
must each name a directory holding the marker, or the run panics before it
reads, as an unusable path does today. The message says that the committed
paths are aliased and how to build a view. `nas_timing`'s header goes on
naming the filesystem it reads from, through the view, not the view's own.

### Docs

- The module's list of variables in `match_experiment.rs` says that each
  library root is a view, and adds the builder's three variables.
- AGENTS.md, under "Build and test": a run reads the library through an
  alias view, never the library itself. It names the variables, not what
  the map holds or where it is.
- A short `docs/notes.md` section records the decision and the first build's
  counts.

## Local steps (with this approval)

1. Derive the map from the local alias table: the rows the experiment's own
   files need.
2. Build a view of the test library and of every root a pending run needs;
   rebuild after the library changes.
3. The local evidence directories of the match experiment hold unaliased
   names. Move each original to a local backup, and put a copy aliased by the
   same rule in its place. The seven pinned score files must then match their
   committed digests.
4. Give the one corpus directory the code names by an alias that name, then
   run the gate with `TAIYAKU_CORPUS` set.

## How we know it works

- Unit tests of the alias rule, of the link-or-directory choice, of the
  refusals, and of the guard's message, each watched failing against its
  defect applied by hand.
- The first build over the test library: every committed path present, or
  each missing one explained by a change to the library since it was
  measured.
- One run through the view that today goes on partially (for example the
  print members' draft, which writes no figure) finds every directory.
- With the guard, the same run pointed at the library itself refuses.
- The full gate.

## Left to the builder

The functions' names and the message's words; where the check of committed
paths gets each list from; how `nas_timing` finds the mount of what it reads.
