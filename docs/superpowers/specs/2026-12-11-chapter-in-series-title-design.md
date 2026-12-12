# A chapter phrase in a series title (O836)

Status: approved by the owner, 2026-12-11.

## Intent

Some series carry a chapter phrase in their own title. The NAS's Manga/Volumes
tree holds "No Game No Life Chapter 2 - Eastern Union Arc - v01" to "v03",
three volumes of a series titled "No Game No Life Chapter 2 - Eastern Union
Arc". The seeded `builtin-chapter` rule reads the first chapter phrase anywhere
in a name (`taiyaku_read::chapter_number`), so it reads "Chapter 2" from the
title, and derive files all three volumes into one chapter entry titled
"Chapter 2", with matching on and with it off (O836). The owner wants this
fixed before the Manga import scans that tree.

## Goals

1. The three NGNL files become volumes 1 to 3 of their series, with matching on
   and off, and no chapter entry holds them.
2. A loose chapter of such a series is placed in its entry by the number after
   the title ("... Eastern Union Arc - c005" is chapter 5, not 2).
3. A name whose series title holds no chapter phrase reads exactly as today:
   its chapter, its place in an entry, and whether it is loose.

## Non-goals

- Grouping "No Game No Life Chapter 2 - Eastern Union Arc" with "No Game No
  Life": they stay two series, as the files name them (controller's call).
- A chapter number from a regex rule's `chapter` capture: a hand rule means
  what it says, so it is kept as written.
- `chapter_number`, `read_chapter_name`, the CLI's frozen reader and the
  directory reading in `rules/shape.rs` keep their behaviour.

## Anti-goals

A fix that changes how a volume-first name ("Kaguya-sama wo Kataritai - v02
c029", "Vol. 3 Ch. 21") or RuriDragon's "Chapter 15 - Volume 2" reads.

## Constraints

- The chapters design (`2026-12-02-content-matching-chapters-design.md` §1)
  rules that a name giving a chapter number is a chapter whatever volume it
  also gives. This design narrows what a name "gives": a chapter phrase inside
  the series title can be the title's. §1 gets one line pointing here.
- `read_chapter_name` must agree with the CLI's frozen reader over the
  committed `names.tsv`, and `names_tsv_is_the_committed_list` recomputes
  `chapter_number` over it. Both readers stay as they are; the new behaviour
  lives in what their callers in the library hand them or where they start.
- No migration and no dependency change. New production code is clean under
  pedantic clippy (lint PR C makes it blocking; `too_many_lines` excepted).
- The 5c-2 branch rewrites `derive::is_loose` and adds `Resolved::is_chapter`
  and a Tachidesk arm in `rules.rs`. Whichever lands second rebases.

## Approaches

1. **The title skip** (the owner's pick, 2026-12-11). A chapter phrase inside
   the series' own title is part of the title; the chapter is read from the
   text after it. It matches how `part_number` already passes over a title's
   own "Part 4" (`naming.rs`), changes a reading only where a title holds a
   chapter phrase, and has to reach both places a name's chapter is read.
2. **The order rule.** A chapter phrase before a volume number is title. One
   change in `naming.rs`, but it misreads "Ch.5 Vol.2", and it would turn
   RuriDragon's "Chapter 8 - Volume 2" into volume 2 if "Volume" ever became a
   volume marker, against §1 of the chapters design.
3. **The directory echo.** A chapter phrase the file's directory name also
   carries is title. It misses a series whose title comes from the name, and
   costs as much as 1.

## Design

- **Which title.** The series the rules give once every rule has run and
  before O89's reconcile restores a directory's qualifier, whichever rule set
  it. The seeded chapter rule (ordinal 3) runs before the seeded name capture
  that sets a series in a flat root (ordinal 4), so the check cannot run in
  rule order (controller's call).
- **When it applies.** Only to a chapter a `builtin-chapter` rule read, and
  only when the text that rule read begins with the series title, compared
  ignoring case (controller's call). The chapter is then read from the text
  after the title; when that text gives none, the file has no chapter read and
  derives as any name without one. A series captured from the same name counts
  as its title only where a volume is read after it (owner, 2026-12-11, after
  the real-name run). Only a title that holds a chapter phrase of its own is
  skipped; any other reads whole, so Goal 3 holds by construction
  (controller's call, after the whole-branch review).
- **Placing.** Where `derive::classify` reads a chapter's place in its entry
  from its name (`chapter_entry::place_in`), the same skip applies, against
  the series after O89's reconcile, and only where the rules read the chapter
  after the title. `chapter_entry::place_of`, which `derive::is_loose` asks
  for an extra or range mark, reads the whole name (O867).
- **Unchanged.** An admin's hand chapter number still wins over the name
  (chapters design §1).

## Left to the builder

- Where the after-every-rule check lives in `rules.rs`, and how it records
  that the chapter rule no longer gave a chapter.
- Whether "ignoring case" uses an existing fold helper.

## Checks that prove it

- The three NGNL names, derived with matching on and off: three volumes of
  their series, no chapter entry. Each test is watched failing on main.
- "No Game No Life Chapter 2 - Eastern Union Arc - c005" reads chapter 5 and
  is placed as chapter 5.
- A name that does not begin with its series' title, and a regex `chapter`
  capture, read as before.
- Real names: every name in the NAS listings, the Tachidesk names, the corpus
  and manga-test, resolved under the seeded rules before and after. The
  prediction (only the three NGNL names change) is committed before the run.
- The gate runs with `TAIYAKU_CORPUS` set.

## Docs

Close O836 (status row and the counts), a notes section with the real-name
result, and the one line in the chapters design's §1.
