# Aligning editions

`taiyaku align` pairs editions of a volume page by page and, with `--write`,
writes the result to a sidecar, `taiyaku.json`, which [the sidecar
format](../sidecar.md) describes. This page covers the commands that make,
check and query an alignment, and the two that help pick which copy of a
volume to keep.

## Pairing two editions

```sh
# pair a Japanese edition (`raw` here) with an English one and write the sidecar
taiyaku align raw-v01.cbz -- en-v01.cbz \
    --name-a raw --name-b en --write taiyaku.json

# one volume against the seven chapter files it corresponds to
taiyaku align raw-v01.cbz -- en-c001.cbz en-c002.cbz en-c003.cbz

# add an alt edition, a translation other than the publisher's (`en-fan` here),
# to the same document — --write merges
taiyaku align raw-v01.cbz -- en-fan-c001.cbz --name-b en-fan --write taiyaku.json
```

Several members on either side of the `--` are concatenated before solving,
which is how chapters map onto a volume and how two tankōbon map onto one
deluxe edition. [Supported files](files.md) lists what a member can be.

## Spreads

One edition joins a double-page spread into a single wide image where the
other splits it in two, and `align` splits the joined one by default —
measured across the corpus, unhandled spreads make a correct alignment look
broken, so there is no case for making that opt-in. `--no-split-spreads` gives
the page-level diagnostic instead; it cannot write a sidecar, because a
sidecar records which pages are joined spreads and that path does not detect
them.

`align --stats` prints the figures the answer was reached from: what
calibration measured of the two editions, and what shape the alignment came
out. A refusal with no numbers beside it is not reviewable, and these are the
numbers.

## Checking what it decided

```sh
taiyaku verify raw-v01.cbz -- en-v01.cbz --out report.html
```

`verify` shows what the alignment decided, in the report `--out` names.

## Looking up a page

```sh
# reading page 47 of the Japanese edition, which English page is in front of you?
taiyaku lookup taiyaku.json raw en 47

# and between two editions that were never aligned to each other directly
taiyaku lookup taiyaku.json en en-fan 45
```

## More than two editions

A work can hold any number of editions. One is the **hub** and every other
aligns only to it, so adding the fifth costs one alignment rather than four; a
lookup between two editions with no alignment between them composes through
the hub and says so. Measured on the primary corpus volume at five editions:
0.91% of pages resolve directly but not through the hub, and nothing resolves
to two different places.

`taiyaku topology <hub>... -- <spoke>... -- <spoke>...` checks that bet on
your own material: it solves the star and the all-pairs the star replaces, and
reports what composition loses. It compares unsplit pages rather than the
sidecar's slots, so a spread one edition joins and another splits is simply
lost to it — which is why it reports 2.12% on that same volume against the
0.91% above. The two measure the same property and are not expected to agree.

## Group pages and text regions

```sh
taiyaku credits en-fan-c*.cbz --sidecar taiyaku.json
taiyaku regions raw-v01.cbz --sidecar taiyaku.json
taiyaku score --sidecar taiyaku.json raw-v01.cbz
taiyaku score --sample corpus
```

`credits` answers which of an edition's pages are the group's own matter —
donation cards, staff credits — rather than the work. It prints them;
`--write` puts them in the sidecar.

`regions` answers where the text is on each page. It prints the blocks;
`--write` puts them in a sibling `<stem>.regions.json`. It does not yet find
them reliably — see
[`docs/status.md`](../status.md#what-is-known-to-be-wrong-or-missing), "What
is known to be wrong or missing".

`score` answers how well `regions` finds them. It scores what `regions`
detects against boxes a person drew in a sibling `<stem>.truth.json`, as five
outcomes per box rather than a hit-or-miss — a merged panel and a split word
are different failures. `score --sample` answers which pages should be
labelled by hand in the first place.

## Which copy to keep

Before any alignment there is often a prior question — you have three copies
of volume 1 and want to know which one to keep. Two commands answer it, and
neither moves, renames nor deletes anything:

```sh
# which volumes in a release directory have more than one copy?
taiyaku inventory releases/

# for one such set, which copy is worth keeping?
taiyaku duplicates v001-c0 -- v001-c1 --against raw-v01.cbz
```

They print what they found and leave the acting to a person. `inventory`
groups candidate copies by the volume number in the name, and prints a group
whose name it could not parse whether or not it is duplicated — a candidate
that vanishes from the output is the silence this whole project is written
against. `duplicates` then runs the protocol over one set: signatures first,
then every unordered pair solved once, then a clustering on identity and a
ranking of what is genuinely distinct. `--against` names a reference edition,
which is the only thing that can tell two copies that refuse each other apart.
