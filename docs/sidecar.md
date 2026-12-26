# The sidecar format — draft

**Status: draft, with both open questions now settled.** Everything here is
settled by measurement against the corpus; see `notes.md` for the evidence behind
each decision.

`taiyaku.json` sits beside the archives it describes and records how the editions
of one work correspond to each other. It is the product: the reader here exists
to prove the format is useful, not to be the only thing that reads it.

Design goals, in priority order: human-readable, diffable in git,
hand-correctable, and forward-compatible so an L0-only reader can ignore L1 and
L2 fields it does not understand.

## Producing and consuming one

```
taiyaku align  <a>... -- <b>... --write taiyaku.json \
               --title NAME --name-a raw-mono --name-b en-mono
taiyaku align  <a>... -- <c>... --write taiyaku.json --name-b en-fan
taiyaku lookup taiyaku.json raw-mono en-mono 47 48
taiyaku verify <a>... -- <b>... --sidecar taiyaku.json --out report.html
```

The second line adds a third edition to the document the first wrote. `--write`
merges rather than overwriting, and on a merge the a-side **is** the hub — the
file names its own — so `--name-a` is optional there and an error if it names
anything else. That is what keeps the topology a star rather than letting it
drift towards all-pairs one convenient alignment at a time. `--direct` overrides
it for a pair that has earned a direct edge, and requires `--name-a` because
there is then no hub to fall back on.

Two things a merge refuses, because both would produce a valid document that
means something other than it says: an alignment solved under the other reading
direction, and an a-side whose members no longer hash to what the document
records. The second is not hypothetical — the library holds two files both
claiming to be volume 1 of the same work.

`verify --sidecar` takes the alignment from the file rather than the solver,
which is what makes a hand correction reviewable: edit the runs, render again,
look at what changed.

**It identifies the two editions by content**, hashing the members it was handed
and matching them against the document, rather than being told or guessing.
Paths cannot do this — the document's are relative to itself and the caller's to
the working directory — and position cannot either: taking the first alignment
worked only while a document could hold one. Against a five-edition document it
rendered a confident contact sheet of a pair nobody asked about, reporting
`sound` over 103.7% of the pages paired, which is the one failure this report
exists to prevent. Members that are not an edition of the document are refused,
and the error names the editions that are.

It goes through the same routing a lookup does, so a **composed** pair renders
too, and says so:

```
alignment from taiyaku.json: en-mono -> en-color, composed through raw-mono (7 runs)
7 runs | 192/194 pages paired (99.0%) | 3.6 runs per 100 pages | sound
```

That is the alignment most worth putting in front of a person, because it is the
one no solver ever checked.

Fingerprints are cached under `.taiyaku-cache/`, keyed by each member's SHA-256,
so re-solving costs milliseconds rather than seconds — measured at 3.4 s cold
against 189 ms warm for one volume pair. The cache stores page dimensions and
hashes, including both halves of every landscape page, so the spread rule can
change without invalidating anything.

`.taiyaku-cache/` is the fingerprint cache alone wherever `$XDG_CACHE_HOME` or
`$HOME` is set, which is every ordinary environment. `taiyaku serve` keeps its
own cache — one generated JPEG per edition for the OPDS feed, plus filmstrip
tiles and reading-size pages — under the platform cache root instead:
`$XDG_CACHE_HOME/taiyaku`, or `$HOME/.cache/taiyaku` where that is unset, with
`covers/` and `thumbs/` beneath it. `serve --cache DIR` overrides all three.
It used to sit at `.taiyaku-cache/covers`, relative to wherever the server
happened to be started from, which meant a second cache and a regenerated
volume for every launch directory. That relative path survives as the last
resort, for the case where neither variable is set — a `systemd` unit without
`Environment=HOME`, a bare `env -i` — and there the two caches share a tree
again, so clearing `.taiyaku-cache/` throws away the expensive half too. It is
the one rule that prints: a line on stderr naming the directory it settled on
and the `--cache` flag that pins it, because a cache landing somewhere
surprising in silence is the defect the move exists to remove. See
`status.md`'s note on the on-disk caches, O11, for what the server's does and
does not do.

`lookup` exists to prove the format carries what was solved: it reads the
document with no archives present and no solving, and its answers match what
`align` printed. On Go-Toubun volume 1, raw page 47 resolves to the right half
of English page 45 either way.

Every call also prints how far the answer can be trusted and by what path,
alongside the title line. All four shapes, against the five-edition Go-Toubun
document:

```
$ taiyaku lookup taiyaku.json raw-mono en-mono 47
Go-Toubun no Hanayome | 5 editions | reading RightToLeft
  alignment raw-mono -> en-mono: sound, average run 64.3
  raw-mono   47 -> en-mono   45 right half

$ taiyaku lookup taiyaku.json en-mono raw-mono 45
  alignment en-mono -> raw-mono: sound, average run 64.3, from the stored raw-mono -> en-mono edge
  en-mono   45 -> raw-mono   47

$ taiyaku lookup taiyaku.json en-mono en-fan 45
  alignment en-mono -> en-fan: FRAGMENTED, average run 26.9, composed through raw-mono
  en-mono   45 -> en-fan   85

$ taiyaku lookup taiyaku.json en-mono en-mono 45
  alignment en-mono -> en-mono: identical edition
  en-mono   45 -> en-mono   45 right half
```

The second and third answers are the ones only a hub makes possible, and the
third is only as good as its weaker leg — `raw-mono -> en-fan` is the
`FRAGMENTED` one, and the composed line says so rather than inheriting the
`sound` of the other leg. Composition agrees with walking the legs by hand:
en-mono 45 → raw-mono 47 → en-fan 85.

The trust line is printed on every call, not only a bad one — a warning that
appears sometimes teaches a reader to skip it. It reports rather than refuses: a
`FRAGMENTED` alignment still resolves every page it can, because `lookup` exists
to show what the format carries, including on the files most worth inspecting.
Naming the path is part of the same principle: a composed answer is weaker than
a direct one, and a `no counterpart` under a `composed through` line is the
predicted hub-gap case rather than a broken tool.

## Shape

```json
{
  "taiyaku": 1,
  "work": {
    "title": "Go-Toubun no Hanayome",
    "reading": "rtl"
  },
  "editions": {
    "raw-mono": {
      "label": "Raw, monochrome",
      "members": [
        { "path": "Go-Toubun no Hanayome - v01.cbz", "sha256": "3f9a…", "pages": 195 }
      ],
      "spreads": []
    },
    "en-mono": {
      "label": "English official, Kodansha",
      "members": [
        { "path": "Go-Toubun no Hanayome - v01 (2018).cbz", "sha256": "c104…", "pages": 187 }
      ],
      "spreads": [4, 45, 46, 49, 90, 121, 152]
    }
  },
  "hub": "raw-mono",
  "alignments": [
    {
      "from": "raw-mono",
      "to": "en-mono",
      "by": "solver",
      "solver": { "hash": "dhash-16", "floor": 0.69921875 },
      "quality": { "verdict": "sound", "slots": 195, "paired": 193, "avg_run": 64.33333 },
      "runs": [
        { "a": "0",     "b": "0",     "margin": 0.08984375 },
        { "a": "1" },
        { "a": "2-5",   "b": "1-4R",  "margin": 0.24609375 },
        { "a": "6" },
        { "a": "7-194", "b": "5-186", "margin": -0.12890625 }
      ]
    }
  ]
}
```

That is the real alignment of Go-Toubun volume 1, not an illustration, and the
figures are byte-for-byte what the tool writes. `margin` and `floor` are `f32`s
and neither is rounded on the way out: each is written to as many digits as it
takes to round-trip that `f32`, and no more. The eight decimal places on
`margin` and `floor` are a property of these particular figures rather than of
`f32` serialisation. Every margin and floor here is a multiple of 1/256, which
is the scale a 256-bit hash distance lands on — 0.69921875 is 179/256 — and a
floor of 0.75 would print as `0.75`.

`avg_run` is stored differently, deliberately. It is an `f64` — widened, along
with the spread-detection and run-length arithmetic behind it (`slot.rs`,
`solve.rs`), to close a `cast_precision_loss` suppression that `f32` could not
close without one — but it is *rounded to five decimal places* before it is
written, rather than left at whatever the arithmetic produced. The
unrounded figure was never a considered precision: at `f32` it happened to
round-trip at six-ish digits (`64.333336`), and at `f64` the same division
prints sixteen (`64.33333333333333`) — neither digit count was chosen
by anyone, both are just where a binary fraction's decimal expansion happens to
stop being exact. Five is chosen instead: this field's whole job is to be read
by a person without opening the archives — the design goals above put
human-readable and diffable first — and sixteen digits serves neither, while
five reads at a glance and diffs cleanly.

Five rather than the two this field's consumers would justify. Nothing reads
the stored value back for a decision: `verdict` always recomputes from the
runs, using the unrounded average, so rounding this field changes no verdict,
only what a reader sees; `docs/status.md` reports these figures at two decimals
and `lookup`'s trust line prints one. Two would have been the minimum that
serves every current reader. Five is the house default — the extra digits cost
three characters against sixteen, and keep the stored figure from ever being
the reason a later reader has less precision than they wanted. It stays a
five-decimal figure on the page, too, rather than a `64.33333000000001`:
`avg_run` is a ratio of two slot counts, so the rounded quotient's shortest
round-tripping form never runs past five decimals for any total and count a
physical volume can produce — checked across all of them rather than assumed.
Rounding also happens where a figure is *printed* rather than stored:
`lookup`'s trust line reports this alignment as an average run of 64.3. Five
runs for 195 pages.

## Why it is that short

The staircase of offsets that earlier passes recorded — −1, −2, −4, −5, −6, −7,
−8 — was **entirely an artifact of joined spreads having no representation**.
Once a spread is two slots, the volume is two front-matter gaps and then a single
constant offset from page 7 to the end.

That is the strongest argument for the slot model: it does not merely recover
lost pages, it makes the correspondence simple enough to read at a glance, which
is what "hand-correctable" was always supposed to mean.

## Definitions

### Work

`reading` is `"rtl"` or `"ltr"` and is **required**. It decides which half of a
joined spread is the earlier page, and the alignment cannot derive it: the solver
is monotonic, so a spread whose halves are listed in the wrong order simply loses
one of them. This is measured, not theoretical — listing halves in image order
rather than reading order cost exactly half the recoverable pages.

### Scope: one sidecar per work, not per volume

**Settled by testing rather than argument.** Three Go-Toubun volumes flattened
into one edition on each side, aligned in a single pass:

```
585 slots against 580, thirteen runs, 578 of 585 pages paired
```

Thirteen runs where solving the three volumes separately gives fifteen, because a
run merges straight across a volume seam when the offset does not change there.
Volume boundaries need no representation at all, and the edition model needed no
change to reach series scope.

Two consequences worth stating:

- **Chapter membership stops being a question.** If an edition is the whole
  series, nobody has to know which chapters constitute volume 5 — the alignment
  places them. The corpus twice showed declared membership to be wrong, and at
  series scope it simply does not matter.
- **A reader opens one file per work** rather than finding and merging fourteen.

The honest costs. A change to any member re-solves the work, though the
fingerprint cache is keyed per member so only the changed one is re-read. And a
sidecar for a multi-edition work cannot "sit beside the archives" in any
meaningful sense, because the editions live in different trees — `Manga/`,
`Manga (RAW)/`, `Manga (Chapters)/`. Paths stay relative to the sidecar, so
`../../Manga/…` is expected and fine; the natural homes are beside the hub
edition or a central directory holding one file per work.

### Edition

An edition is a named, ordered page sequence assembled by concatenating its
`members`. One raw volume may correspond to six chapter archives on the other
side; both sides flatten before anything else happens, so volume-against-chapters
is not a special case. A member is a volume, a chapter file, or a directory of
pages — an edition is however many of them the work spans.

- `path` is relative to the sidecar. The server sends it as stored only to an
  administrator signed in by browser or password; anyone else, an
  administrator's API key included, is sent each member's file name in its
  place (O280).
- `sha256` is over the member file, so a reader can tell the archive was replaced
  and the alignment is stale. This is not hypothetical: the library contains two
  files both claiming to be volume 1 of the same work, only one of which is.
- `pages` is the member's image count, which lets a reader detect a mismatch
  without opening it.
- `spreads` lists the indices, in the edition's flat page sequence, of pages that
  are joined double-page spreads. Detection is by aspect ratio and is cheap;
  storing it means a reader never has to re-derive it.
- `credits` lists the indices, in the edition's flat page sequence, of pages that
  are a translation group's own matter rather than the work — donation cards,
  staff credits, recruitment ads. A reader may keep them out of the reading flow
  and open them deliberately; they are never deleted or hidden. **Page indices,
  like `spreads`.** Absent and empty both mean nothing has been classified.
  Unlike `spreads`, which is measured from the image's aspect ratio, this is the
  output of a heuristic — `taiyaku credits` proposes it and a person writes it —
  so a reader consuming it should treat it as an assertion about presentation
  and not about the work.

### How a member becomes pages

**Normative.** An edition's page sequence is derived rather than stored, so a
reader that derives it differently disagrees with every run in the file — and
disagrees silently, because `sha256` still matches and `pages` still matches.
The bytes are right, the numbering is not, and nothing in the document can
detect it. These rules are therefore part of the format:

1. **Concatenate `members` in the order given.** It is a JSON array and its
   order is the page order. Do not re-sort it: paths are relative to the
   sidecar and may point into unrelated trees, so their names need not sort
   into reading order at all. The writer's job is to put them in it.
2. **Within a member, the pages are its image entries sorted by whole path in
   natural order** — not the order the archive stores them in, and not by
   basename.
3. **An entry is a page if its extension is an image extension** — `jpg`,
   `jpeg`, `png`, `webp`, `gif`, `bmp`, `avif`, `tif`, `tiff`, `jxl`, matched
   case-insensitively. Directories, anything under `__MACOSX`, and any entry
   whose basename begins with `.` are excluded. `pages` counts exactly these,
   so a `ComicInfo.xml` neither counts nor shifts the numbering.

A member that is a directory of images in a library directory is the files that
the library directory's scan takes in. A page file or a directory beneath it
that an exclude pattern covers, and a library directory nested in it, are not
entries of the member: they are in neither `pages` nor `sha256`, and shift no
number. An edited pattern counts once a scan has walked by it and the book has
been written again from that scan. `taiyaku align` is given paths and knows no
patterns, so it takes in every page beneath such a directory.

Natural order, precisely enough to reimplement: split each path into runs of
ASCII digits and runs of everything else. A digit run is compared as a number,
and takes a following `.` plus digits into the number so `005.5` reads as one
value rather than as `5`, `.`, `5`. Other runs compare case-insensitively. A
digit run sorts before a text run, so `9.jpg` precedes `cover.jpg`. Equal
prefixes fall back to the shorter name first.

**Each of the three rules is a case the corpus contains**, and they are not
equally dangerous:

| Rule | If a reader gets it wrong | Measured |
| ---- | ------------------------- | -------- |
| Not stored order | a different sequence for over half of all archives | stored order differs from name order in **32 of 57** cbz files |
| Whole path, not basename | chapters interleave and the volume is unreadable | **2 of the 7** archives nesting pages in directories sort differently the two ways |
| Non-images are not pages | the page count is over by one and every page after it shifts | **12 of 57** carry a `ComicInfo.xml` |

The second is the one worth dwelling on, because it fails worst. Go-Toubun's
Full Colour edition nests pages under `Chapter 15 - What They Have
Accumulated/` and carries a `ZBlank (1).jpg` in every chapter directory. Sorted
on the basename, every chapter's blank page sorts to the front and the chapters
interleave — not an off-by-one but a shuffle.

**What generalises and what does not.** The counts above are this corpus and
should not be read as frequencies of the wider world. The *rules* generalise,
because CBZ is a zip plus a convention: the format has no page-order field, so
every comic reader recovers page order by sorting entry names, and an archive's
central-directory order is only ever an artifact of whichever tool last packed
it. Repacking is routine, which is why a third of these files disagree with
their own stored order.

The one figure that is genuinely local is the natural-versus-lexicographic
distinction. Within an archive it made no difference anywhere: **0 of 57** sort
differently the two ways, because page names inside an archive are
zero-padded often enough that the two agree. It is specified as natural because
it is load-bearing one level up, on `members` — `c005.5.cbz` sorts *before*
`c005.cbz` lexicographically, and that bug cost a whole volume assembled out of
order, measured at 88.7% monotonic against 91.3% once fixed. A reader
implementing plain lexicographic sort inside archives will probably not notice;
one implementing it over chapter files will.

### Slots and run notation

A **slot** is one alignable unit: a whole page, or one half of a joined spread.
An edition's slot sequence follows from its pages and its `spreads` list, in
reading order. For `en-mono` above, whose page 4 is a spread, the sequence begins:

```
slot 0 → page 0
slot 1 → page 1
slot 2 → page 2
slot 3 → page 3
slot 4 → page 4, right half     (right first, because reading is rtl)
slot 5 → page 4, left half
slot 6 → page 5
```

Runs address slots, but are written in page terms so a human can read them:

- `"7"` — page 7, whole
- `"4R"` / `"4L"` — the right or left half of the spread at page 4
- `"2-5"` — a contiguous slot range, inclusive at both ends
- `"b": null` — the pages in `a` have no counterpart

Both sides of a paired run cover the same number of slots. That invariant is what
makes a run expressible as two endpoints instead of a list of pairs, and it holds
because spreads are expanded on **both** sides — an edition can join a spread the
other one splits, in either direction, and the corpus contains both.

`margin` is the **weakest** per-page margin over the runner-up anywhere in that
run. Similarity is deliberately not stored: a chapter divider that resembles all
nine of its siblings scores 0.98 and means nothing.

Taking the minimum makes a long run only as trustworthy as its worst page, which
is why the 188-page run above reports −0.133 while nearly every page in it is
comfortable. That is the conservative reading and the right one for "does this
run need a human", but it means **a run-level margin cannot shade individual
pages**. A report wanting per-page confidence has to recompute it from the
fingerprints, which the cache makes cheap; the stored number is a summary for
readers that have only the document.

A negative margin is kept rather than clamped. It marks a page where the solver
passed over a better-scoring candidate to keep the sequence monotonic — usually
correct, occasionally the thing most worth looking at.

### Alignments and the hub

`hub` names the reference edition. Every other edition aligns to it, so an A→B
correspondence can be recovered by composing A→hub→B. That composition is
validated rather than assumed: across 4,815 page comparisons on two series, it
disagreed with a direct solve four times, all in the weakest pairing in the
corpus. Loss is about 1.7%, in the safe direction — a reader sees "no
counterpart" rather than a wrong page.

`resolve` answers any ordered pair of editions, trying four things in order:

| Case | How |
| ---- | --- |
| The same edition on both sides | identity, without consulting an alignment |
| A stored A→B edge | walked as stored |
| A stored B→A edge | reversed |
| Neither | A→hub→B, each leg a stored edge in whichever direction it is kept |

**A stored edge is the whole answer, including when it is present and cannot be
read.** Falling through to the hub there would answer a different question than
the one asked — not "where does this edge send the page" but "where does some
other path send it". `Sidecar::trust` makes the same choice for the same reason,
so the two now agree about which paths exist.

Reading an edge backwards is permitted because **the solver is symmetric on the
pairing relation**, which is measured rather than assumed: across five pairs in
two series, including the widest length mismatch in the corpus at 195 slots
against 240, every paired run is identical to its transpose. Only the one-sided
gap runs differ, which is by construction. This is what lets the format store
N−1 edges rather than 2(N−1) — had inversion been lossy, every spoke would need
both directions kept.

Composition is a read-time operation and is never written back. A composed run
carries no `margin`: the two legs' margins are not combinable, since the minimum
over a composed run is not the minimum of the legs' minima.

Direct edges are permitted for pairs where composition demonstrably loses, and
`align --direct` records one. The measurements say where to spend it: editions
furthest from the hub lose 3.5% to each other, editions sharing the hub's page
count lose under 0.5%.

`by` is `"solver"` or `"hand"`. A hand-corrected run must survive a re-solve;
this is the field that makes the correction UI more than a viewer.

**What a merge does with a hand-corrected run.** Where a re-solved spoke's
members are unchanged — same members, same ordered `sha256` sequence — every
hand run on its edge carries across the merge unmodified, and the merge
reports how many. Where the merge would replace a spoke that holds any hand
runs, it is refused outright, naming the spoke and how many corrections are
at risk, rather than silently discarding them: a hand correction addresses
slots of a specific archive, and carrying it across a replacement would
resurrect a run pointing into slots of an edition that no longer exists.
The same bytes under another `spreads` list are other slots, but only the pages
whose flag changed lose theirs. A spoke re-solved with different spread flags
carries every hand run that names no such page, and is refused where one does.
A merge is also refused whenever the edition it was solved against does not
present the slots the document's copy does, naming both `spreads` lists, and
where a hand run cannot be carried because a span names a slot its edition does
not present. A merge leaves one edge between the two editions, so it is refused
as well where a second one holds a hand run.
Where the spoke is replaced and holds no hand runs, the merge proceeds
exactly as it would have before hand runs existed. What should become of a
correction addressing bytes that no longer exist — once a spoke a hand run
addressed is legitimately replaced — is not answered by any of this;
refusing is what stops it being answered silently.

An import into the library does not refuse over a hand run, because `serve`
must start: for each pair of hub and spoke the document aligns, it takes the
document's alignment and carries what it can. Under other spread flags a hand
run keeps every pair of slots that both still stand, and a whole page paired
with nothing or with a whole page changed the same way, and is cut around the
rest; over other bytes, other page counts or the other reading direction, it is
dropped. `library import` prints how many were carried whole and how many were
not (`carried_hand_runs`, `dropped_hand_runs`), and `serve` warns of the second
when it starts. A hand run between two editions the document does not align
is left as it is and not counted, though its slots may have moved.

A correction is 1:1: asserting that slot `a` of one edition pairs with slot
`b` of another takes `b`'s target from whichever slot held it before, so a
single correction can leave a second slot unpaired — the slot that lost its
target becomes a gap, exactly as if nothing had ever paired with it.

`note` is free text on a run, for whoever corrected it to say why:

```json
{ "a": "47-50", "b": "45R-46L", "by": "hand",
  "note": "solver split the spread; both halves check out" }
```

This exists because JSON has no comments, and it is the better answer anyway.
**A comment would not survive the next re-solve** — the writer regenerates the
file and any annotation floating beside the data is gone, in any format. A field
survives, is attached to the run rather than merely near it, and the verification
report can show it. Anything worth writing down about an alignment is data.

### Quality and trust

An alignment may carry a `quality` block:

```json
"quality": { "verdict": "sound", "slots": 195, "paired": 193, "avg_run": 64.33333 }
```

`verdict` is `"refused"`, `"fragmented"` or `"sound"`. `slots` and `paired`
count the alignment's own `from` side — whichever edition the alignment itself
calls `from`, not necessarily the side a caller looked from. `avg_run` is the
mean length, in slots, of the runs that paired, rounded to five decimal places
for storage — see "Shape" above for why, and for how that differs from
`margin` and `floor`.

The verdict is a function of the runs, not of calibration, which is why it sits
on the alignment rather than inside `solver`: the floor decides whether the
solver accepted a pairing at all, and says nothing about how coherent the
result is once accepted. Two alignments calibrated to the same floor can still
land on opposite verdicts.

A reader of this library never reads the stored block directly.
`Sidecar::quality_of` recomputes it from the runs on every call, and
`Sidecar::trust` is the verdict-only view, composed through `hub` when there is
no direct edge and taking the worse of the two legs. A hand edit to the runs
cannot leave a stale verdict standing beside them, because nothing here trusts
the block over the runs it summarises. Identity is the one exception: an edition
corresponds to itself regardless of what a self-alignment's runs would say, so
`trust(x, x)` is always `sound`.

That is a rule for every reader, not a habit of this one. The stored block is a
summary of the runs beside it, and a hand edit to those runs can leave it
behind; a reader that can recompute the verdict from the runs **should**, and
should treat the stored block as a hint for readers that cannot. The runs are
the authority.

An absent `quality` block means the document does not say, not that the
alignment is good — every sidecar written before this field existed is silent
in exactly this way. That is a statement about the JSON, not about this
library: `quality_of` never reads the stored block at all, so its presence or
absence changes nothing for a caller. The silence is not blindness: `quality_of`
recomputes from the runs whether or not the block was ever written, so a
pre-field document is still judged correctly the moment it is read, because
the runs it is judged on were always there.

The threshold behind `verdict` is measured, not chosen. Twenty-two needle
pairings — cases with no true correspondence, from art books to Jump issues
aligned against volumes they share no page with — were run through the solver.
Seven cleared calibration and paired **every page they had**, indistinguishable
from a real alignment by coverage alone; run shape was the only statistic that
separated them from genuine pairings, which is why `verdict` judges average run
length rather than how much of the edition was paired. See `notes.md`,
"Twenty-two needles, and margin is not merely tight but inverted".

## Forward compatibility

A reader **must** ignore keys it does not recognise. L1 **may** add a per-run or
per-page transform, L2 adds matched text regions, and an L0-only reader consumes
neither. Version bumps of `taiyaku` are reserved for changes that would make an
old reader wrong rather than merely incomplete.

**Which is why this build refuses to parse a document declaring a `taiyaku`
newer than its own.** The tolerance above is for unknown *keys*; a version bump
is by definition the change that is not additive, so an older binary reading one
is wrong rather than incomplete — and every command that reads a document,
changes part of it and writes it back (`align --write`, `credits --write`,
`regions`, `library import` followed by `export --in-place`) would write a copy
stripped of everything it had no name for, stamped with its own version, over
the reader's only one. `Sidecar::from_json` refuses it, so the refusal is the
same in every command rather than in whichever one remembered to ask; the
library's own import checks it a second time, because a document can reach that
crate as a value rather than as text. Only *newer* is refused: there is no older
version yet, and whoever bumps the number owns what reading a 1 means.

*Corrected again on 2026-08-08, when L2a shipped.* "L2 adds matched text
regions" is wrong about both halves and is kept rather than rewritten, because
what it assumed is the part worth reading. **L2 adds nothing to this document at
all.** Regions live in a sibling file, `<stem>.regions.json` — same directory,
same stem, the convention `<stem>.notes.json`, `<stem>.progress.json`,
`<stem>.truth.json`, `<stem>.library.json` and `taiyaku.stump.json` already
use — on grounds of size: they are per *page*, and one edition of 195 pages at a
handful of blocks apiece is two orders of magnitude more JSON than a file whose
first two design goals are human-readable and diffable in git. That is a
stronger guarantee than this section gives, not a weaker one: an L0 reader does
not merely ignore those keys, it never fetches the file.
And they are not **matched**. Which block corresponds to which block of another
edition is derived at read time from the alignment and stored nowhere, so a
third edition costs one detection run rather than a re-pairing and a hand
correction re-pairs for free — and no stored derivation can outlive what it was
derived from, which is O24's open failure mode. The permission this section
grants is what made the sibling file need no version bump, and it is equally
what would let a stored pairing be added later if the derived one ever proves
insufficient.

*Corrected on 2026-08-08, when L1 shipped.* That sentence read "L1 **adds** a
per-run or per-page transform", and as built it adds neither: the transform a
swap maps the visible rect through is derived at read time from the two drawn
images' natural dimensions, and nothing about it is written down. The permission
is the part that matters and it is unchanged — this rule is exactly why a stored
transform can still be added later without a version bump, so the door stays
open at no cost, which is the reason not to have walked through it on no
evidence. It is the same ground the gatefold question above is deferred on. What
would reopen it is a pair the derived transform cannot serve: it was measured
over twelve corpus volumes and can say nothing about an edition nobody has
looked at. See `notes.md`, "Which derived transform maps a rect between
editions", and `docs/status.md`, §5 of "What comes next".

**A database is now a second consumer of this format.** `taiyaku-library`
projects `taiyaku.json` into SQLite rows — `taiyaku library import` and
`taiyaku serve <sidecar>...` both do it, through the one function that
reconciles a sidecar against existing rows by content identity first — and
`taiyaku library export` projects rows back out to `taiyaku.json` and its
siblings, `<stem>.library.json` (§4.4 of
`docs/superpowers/specs/2026-08-14-library-store-design.md`) among them.

The format remains the interchange, and an existing install that only ever reads
`taiyaku.json` files directly is unaffected: every rule in this document still
describes what a reader must be able to parse, and a library that loses its
database is rebuilt from these files.

**It is not, however, merely a cache.** An earlier version of this paragraph
said the database was "a cache of what a sidecar says … not a second source of
truth for it", and that is not what was built. Import is a *merge*, not a load:
`Sidecar::merge_spoke` reconciles the incoming document against what the rows
already hold, carrying hand-corrected runs forward across a re-solve. So after
one import the rows can differ from the file they came from — deliberately,
that being the correction the reader made — and `taiyaku serve` serves the
merged projection, not the file. The file catches up when someone runs
`taiyaku library export`.

**A hand correction now lands in both copies in the one request.** The reader's
alignment editor writes `taiyaku.json` — the file is still first, being the copy
a person can read, diff and back up — and then the `alignment` and `run` rows,
before the corrected document is swapped into the server's memory. It used to
write the file and memory alone, so until the next `serve` start re-imported
that file the database every request is actually answered from did not know the
correction had happened.

Which is authoritative is therefore a question with a real answer rather than a
nominal one: **for anything a reader edits through the server, the rows are, until
an export**. That is why `library export` refuses to write over a work's source
sidecar without `--in-place`, and why `--in-place` removes a sibling document
whose state is now empty rather than leaving a stale one beside a current
sidecar.

**A document with nothing in it is not written at all**, which is the same rule
read forwards. `<stem>.progress.json` and `<stem>.truth.json` have always
worked this way — a reading position nobody recorded is the absence of a
document, not a smaller one — and `<stem>.library.json` now does too. It used
to be written unconditionally, so every `--in-place` export created a
`{"taiyaku_library": 1, "updated": "…"}` in every work directory in the
reader's library, one whose only field changed on every run: a permanently
dirty file asserting nothing, in a project whose README promises the library is
not modified. `<stem>.notes.json` is the exception and stays one, because the
reader's own `getNotes` reads an empty notes document rather than treating an
absent file as empty.

**The rows are authoritative for a document they have actually held, and for no
other.** A sibling file this library has never read — restored from a backup
after the first import, copied back from another machine, or malformed and
therefore skipped by design — is not a stale copy of anything the database
holds, and `--in-place` leaves it exactly where it is and names it rather than
overwriting or deleting it. That is also what keeps the documented recovery for
a malformed sibling real: fixing the file and importing it again is only a
recovery if the file is still there to fix. Notes and progress are held per
reader, and `library export --in-place` writes one reader's, the lowest
account id's, since `--in-place --user` is refused. So where the rows held a
`<stem>.notes.json` or `<stem>.progress.json` but that account holds no state
for it now and another reader does, `--in-place` keeps that file too and names
it among the files it kept, rather than writing the account's empty notes over
it or removing it for want of a position. The note printed beside it names the
readers whose state this run did not export, and `--dir DIR --user NAME`
exports a reader's state somewhere of its own. Nothing about the *format*
changes; what changes is that a
`taiyaku.json` on disk is now one of two copies, and knowing which is newer is
the reader's to track.

**A sibling document carries its own version, and is refused the same way.**
`<stem>.library.json` declares `taiyaku_library`, `<stem>.notes.json`
`taiyaku_notes`, `<stem>.truth.json` `taiyaku_truth` and `<stem>.regions.json`
`taiyaku_regions`, and a build refuses one newer than it reads, in the words it
refuses a newer `taiyaku` with. A notes document with no `taiyaku_notes`, as
every one was before it was named, reads as version 1. `<stem>.progress.json`
declares `taiyaku_progress`; the supported versions are described below.
An older taiyaku neither writes over nor removes a hand document a newer one wrote
(`<root>/.taiyaku/<key>.library.json`, the same `taiyaku_library` format): a
metadata edit still lands in its rows, and the edit's answer says the file was
left as it is. `library export --in-place` keeps any of its
documents that declares a version newer than this build writes, `taiyaku.json`
included, and names it among the files it kept. And `taiyaku_library` is bumped
for any new field, not only for one that would make an older reader wrong: an
older taiyaku does not merely read that document, it rewrites it from its own
rows and drops every field it has no column for, and the bump is what lets it
see the document is newer than it reads.

**Portable progress.** `<stem>.progress.json` still reads the bare
`{"edition":"raw","slot":193}` form. Version 1 keeps a `positions` array of
edition, slot and `updated` time. Both forms restore a resume position only,
even if that slot is at the end. Export writes version 1 unless at least one
position carries an end observation, in which case it writes version 2:

```json
{
  "taiyaku_progress": 2,
  "positions": [
    { "edition": "raw", "slot": 193, "updated": "2026-08-27 09:00:00",
      "end": { "kind": "comic", "at": { "sha256": "deadbeef", "nth": 0, "page": 192, "half": "left" } } },
    { "edition": "book", "slot": 11, "updated": "2026-08-27 09:24:41",
      "end": { "kind": "epub", "revision": "epub-v1:cafe:12" } }
  ]
}
```

`end` is optional on each version 2 position. A comic observation restores
its original page and half if they match exactly in the imported layout, even
if the slot number changed. One of a whole page that the imported layout holds
as a spread restores on the spread's second half. If the match is missing or
approximate, import uses the recorded slot and drops the observation. An EPUB
observation carries its original revision alongside the recorded slot. Import
preserves the recorded time and still gives existing rows precedence over the
file. Any unsupported progress version is refused; in-place export keeps files
that declare a newer version.

## Previously open, now settled

Both questions were tested against Japanese editions obtained for the purpose.
Neither changed the format.

**1. Gatefolds — resolved, keep `Half`.** Berserk was the strongest candidate
available: nine joined spreads in volume 1, more than any volume in the corpus,
in a series famous for elaborate spreads. Every one measures 3620×2560 against a
1810×2560 page — exactly twice, to the pixel. Tongari and Monster carry none at
all. Across 37 spreads now measured, **not one is anything but a clean double**,
so `spreads` stays a list of page indices and a slot keeps a left/right half.

If a gatefold ever turns up, the migration is still the one sketched before:
`spreads` becomes `[{ "page": 4, "parts": 3 }]` and a half becomes part *i* of
*n*. Worth noting the reason to keep waiting rather than generalise now — a
gatefold plausibly needs geometry rather than a fraction, and that is L1's
problem, not L0's.

**2. Omnibus editions — resolved, `members` needs no change.** Monster's English
Perfect Edition collects two Japanese volumes per book. Aligning the two Japanese
volumes as one edition of two members against the single English member:

```
416 of 444 pages paired, 6.5 runs per 100 pages
```

That is inside the band every correct pairing occupies. The member seam is
visible in the output as an offset change at exactly the right place — the runs
hold a constant +1 offset through page 216, gap for the ten pages of back matter
the omnibus drops, then settle at −14 for the whole of the second volume. Two
members on one side and one on the other needs nothing the format did not
already have, because both sides flatten before anything else happens.
