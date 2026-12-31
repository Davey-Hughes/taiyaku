# Libraries and scanning

A library is a set of directories that taiyaku catalogues into series,
editions, volumes and chapters; a scan reads the files and changes none of
them. This page covers scanning from the command line, how directories
combine, the Libraries screen, matching editions by what their pages show, and
the rules that decide what a path becomes.

On a server, start with [Running it on a server](server.md); the [first
start](server.md#first-start) section makes the first library.

## Scanning a directory

```sh
taiyaku library scan --add /srv/manga
```

`library scan` finds what a library root actually holds and catalogs it —
series, editions, volumes, chapters — without touching any of it. `--add`
remembers the root, so a later run needs no flag. `align`, `verify` and the
other commands in [Aligning editions](aligning.md) still take real file paths,
not names.

`--library NAME` files the directory under that library, creating it, so two
directories (Volumes and Chapters, say) share one library page and one grant.
A name is read without its surrounding white space and without regard to ASCII
case, so `--library manga` files a directory under the library `Manga`.
Without `--library`, a directory is a library of its own, named for the
directory (`Volumes` for `/media/Manga/Volumes`), and so can nest in another
library's directory. A directory another library already holds is linked into
the named library rather than refused, and keeps its settings: one directory,
with one set of settings and one scan, in each library. Without `--library`
such a directory is refused, since no library is named to link it into.
`taiyaku library libraries` lists the libraries.

The first scan reads every archive once to hash it, so on a large library it
takes as long as reading the whole share.

A directory the scan cannot list, or an entry it cannot `stat`, is named in
the scan report under **Paths it could not read**, and the scan goes on
with the rest. What the library already held at or under that path is kept as
it was, and is not counted as gone, until a scan reads the path again. A file
the system will not let the scan open or read is named there as well: the scan
records nothing new for it and reads it again each time until it can. A file
that an earlier version could not read and recorded all the same is read again
only once it changes; `touch` it to have the next scan read it.

A file or directory whose name is not valid UTF-8 is named there too and is
left out of the library, with everything under such a directory; rename it to
have it scanned. Page images are still counted in the directory volume that
holds them, and the scan report may also list such a directory of page images
as gone before it could be hashed. A directory whose own path is not valid UTF-8
cannot be added.

A rescan picks up a corrected EPUB title from the first file in natural order
of the work's hub edition. The work keeps its link and reading progress. If
you set a title by hand, it stays visible; clearing it reveals the updated
title. A missing EPUB title leaves the existing title in place. Title rules,
imported sidecars, chapter entries and volume ranges keep their naming rules.

If a volume number was set by hand, the rescan can keep an EPUB at the same
path on its original work when it has one edition with one shown member both
before and after the scan. If the scan finds another book at that volume
in the series, or editions compete, the usual matching rules apply. Giving
two books the same number by hand does not by itself create a conflict.

Use a different path for an unrelated replacement book. At the same path,
the scanner can treat the replacement as a correction and carry over the
original book's reading progress.

## Copies and spares

The derive that follows a scan reads every directory whichever library holds
it. So two directories, `/media/Manga/Volumes` and `/media/Manga/Chapters`
say, are derived together, and a chapter edition whose files name their volume
joins that volume's work: as another edition where the two directories'
edition keys differ, and as another copy of the volume where they share a key,
as both do by default (`raw`).

Of a volume's copies under one key one is shown: an administrator's pick, else
the taller pages, else the more pages, else the first name. The rest are
spares, which a reader never sees and an administrator lists and picks from on
the work's curation page (`/works/<slug>`, linked from the volume's `i` panel as
**Chapters & copies →**), unless a library reaching one does not reach the copy
shown, or has "Show each copy as an edition of its own" on, on its page: that
copy is then an edition of its own (`raw-2`, …), which its readers see. With
matching by content on, a copy whose series name differs only in case, spaces or
punctuation joins its volume's copies too where its pages match. A ranged name
(`v01-03`) is a book of its own, "Volumes 1–3", listed after volume 1.

With matching by content on, copies of one chapter number whose pages match
(both at least 8 slots, linked within a library with matching on) show one
copy per edition — in a series' chapter entry or in a volume's chapter
edition — chosen by an administrator's pick for that chapter's copy set (choosing
a copy or returning to **Automatic** leaves every other chapter in the edition
untouched), else taller pages (within 3% tying), then more pages, then name
order; while a copy in the set sits under a paused directory and has not been
measured yet, the edition keeps showing whichever single copy it already shows. The other copies are kept as spares beside the
shown chapter, and a volume's own file always stays shown where chapters
share its key. Chapters of different numbers are copies of each other in the
same way where a volume prints both on exactly the same pages: both placed in
that volume by their pages, on the same set of pages of the same volume file,
as when a source holds one of a volume's extras several times under
different numbers. They are not where an administrator numbered one by hand,
where a copy pair stored for the two, or for copies of theirs, scores under the
copy bar (none is stored under 0.3), or where that would make copies of two
chapters that one volume file holds on different pages. A number given by hand
is lost when the chapter is first placed in a volume, and when it becomes a
spare; the chapter can then be folded like any other. Outside a volume, such
chapters still show as extras of their own, unless a volume prints other copies
of the two on the same pages: those here are then copies of each other too. A
chapter copy that a library reaching it would lose as a spare, as that library
does not reach the chosen copy, stays shown beside the chosen copy, so that library still reads the chapter in its place. In a volume's
chapter edition, one that a library with "Show each copy as an edition of its
own" on reaches is an edition of its own (`titletree-2`, …), as a volume's copy
is, for every library that reaches it. Where that would take the chapter out of
its place for a library with the switch off, the copy stays in the chapter
edition instead, and the library with the switch on reads it there, beside the
chosen copy if it reaches both. In a series' chapter entry a copy stays shown
beside the chosen copy with the switch on too. Where every anchored copy of one
chapter number whose pages match lands in one volume, an unanchored copy follows
them into that volume under its own edition key where a library with matching on
reaches both it and that volume file, unless a rule or an
administrator's series holds it back. When chapters from a directory are
placed into one series' volumes more often than any other, that directory's
other unheld loose chapters follow into that series' chapter entry for the
libraries reaching their directory, unless an administrator set a series by
hand on the source or destination entry — leaving them in their own entry
rather than following into an entry held by hand. When unanchored directories
share only `same_number` chapter copy links (no volume anchors), they merge
into one winning series' chapter entry before copies fold — preferring a sole
volume-bearing series, then a strict majority of cross-series copy links among
volume-bearing series, then a sole rule-held series, then the larger
loose-chapter count (breaking ties lexically) — unless a rule conflict or an
administrator's series holds an entry back, while each directory keeps its own
reaching library set. A reader's place on a
chapter copy set aside opens the shown copy's page (clamped to that chapter's
last page when the shown copy is shorter), and a chapter filed as a spare of
its volume's shown copy opens the volume page its pair found. A place saved on a
chapter copy before "Show each copy as an edition of its own" made it an edition
opens the same page of the shown chapter it was matched with. It can open a page
of another chapter where that match is no longer stored, or where the volume's
own file has the same edition key as its chapters.

## How a scan finds a series

**A scan finds a series by its directory.** A directory holding several books,
or even one whose name carries a volume or chapter number, is a series named
after it, and a directory below a root's top named as a volume belongs to the
series above it, unless it holds [comic issues](#comic-issues). A book with no
number in its name, alone in its directory, stands alone in no series, beside the
series on the library page, and so does one directly in a library's directory
unless its name reads a series before a volume number marked with a lower-case
`v`, as `One Piece v01.cbz` does. This is the first of the default rules. It
replaces the rule that took the series from the first directory under the root,
in that rule's place where you moved it; where you changed that rule's pattern or
settings, or turned it off, yours is kept, and the scan report and the rule list
say so.

**A chapter's series named like its volumes' but for punctuation is read as
theirs.** Chapter files often spell a series without the punctuation the
volumes carry: `Bocchi the Rock - v01 c001.cbz` reads as `Bocchi the Rock`, its
volumes as `Bocchi the Rock!`. Where no volume names a chapter's series,
exactly one volume series in any library matches it once case, spaces and
punctuation are dropped, and a library reaches both the chapter and that
series' volumes, the chapter is read as that series: with matching by content
on, it waits in that series' chapter entry, where its pages can place it if a
library with matching on reaches the volume too; with it off, a chapter that is
no extra or range joins the volume its name gives where that volume has a file.
Symbols drop with the punctuation, so `Spy × Family` and `Spy X Family` stay
apart, and two volume series that match alike (`Foo!` and `Foo?`) take no
chapter. A rule's literal series on the chapter keeps it in its own series. A
chapter read this way is placed as a file named with the volumes' series would
be: where an administrator gave that series' chapter entry a series of its own,
the entry takes the chapter in, as it does any new chapter of the series, and
with matching off one that would join its volume by name still does. With
matching by content on in a library that reaches the chapter, through its
directory or a copy of it in another, an entry an administrator gave a series
would keep it from being placed by its pages, so there the chapter is not read
as the volumes' series where that would put it in such an entry, or in the same
libraries as an entry an administrator gave the volumes' series: it keeps its
own, and its pages can place it in its volume once a library with matching on
reaches the volumes too. A chapter such an entry already holds stays in it,
though, and its pages do not place it: one read as the volumes' series before
the administrator gave the entry its series, or while every library reaching it
had matching off (O950). And where every chapter in an entry an administrator
gave a series spells the series as the chapter does, whether that entry stood
in the volumes' series or in the chapter's own, the chapter stays in that entry
with them (O948). The scan report lists each series read this way under
"Chapter series read as their volumes' series".

**A reading-order number is no part of a series.** The file
`03. Fantastic Four v02 (2013).cbz` is volume 2 of `Fantastic Four`. A number
and a space that open a file's name, with or without a full stop between them,
are dropped where the number starts with a zero and another digit (`03. `,
`01.05 `), or where the files of its directory open with different numbers and
no other volume or chapter of the title there has this one. So
`100 Bullets v01` and `100 Bullets v02` keep theirs. A number before a dash
(`01 - Foo v01`) and a range of issues (`410-415 Uncanny X-Men v01`) stay too,
and so does the number in a series named after its directory or by a rule of
yours. What is in the directory can change this: `7 Seeds v01` beside
`86 v01` is a book of `Seeds`, and of `7 Seeds` once `7 Seeds v02` is there
too. The title, tags and cover you gave the series stay on it, and readers keep
their place. Where several numbered series become one, it has the edits of the one
with the most books, or of the oldest of those with as many. The others' edits are
kept but not shown, and so are a numbered series' where a series already has the new
name.

**A title whose numbering restarts is split into runs.** This happens only where
two directories hold the same volume number of the title, in one edition, under
different years in parentheses. Each run becomes a series named after the title
and the run's earliest year:

```
Early 2000s/X-Force v01 (2002).cbz    X-Force (2002)
Early 2000s/X-Force v02 (2003).cbz    X-Force (2002)
Marvel Now/X-Force v01 (2014).cbz     X-Force (2014)
```

A directory is never divided: it joins the latest run that ends before its first
volume, or starts a new one. A volume's own directory
(`X-Force/X-Force v01 (2002)/`) counts as the directory above it. A file with no
year splits nothing, and a directory with no dated volume stays under the plain
title, `X-Force`. A loose chapter that matched the title by its letters alone, as
`Go Go c001` does beside `Go Go! v01`, goes back to a series of its own name when
the title splits. The scan report lists each title it split under "Titles split
into runs".

Only the names are read, so a split can be wrong. Two runs that start in one
year stay one series. A reissue in a directory of its own, with another year,
looks like a run, and once a title splits so can a second copy. To join what is
really one run, add a rule that matches all its files and names their series
with `set_series`, which a scan never splits or renames. Of kind `regex`, matched
on the `name`, the pattern `^([0-9.]+ +)?X-Force v` with `set_series` `X-Force`
keeps the whole title together, with or without reading-order numbers. Join only
what is one run: of the books that share a volume number and an edition, a
joined series shows one, and the rest become spares, which readers do not see.

### Comic issues

A comic archive (`.cbz`, `.cbr` and the like) named by a title and a number is an
issue: `Batman 236 (1971).cbz` is a book of its own, `Batman #236`, in its
directory's series. Its number orders and labels it, and never makes two files
copies of one book.

**What counts as an issue.** The number counts where it has a `#`
(`Mickey Mouse #034`), a leading zero (`05`), three digits (`Uncanny X-Men 346`)
or an "of" (`03 (of 06)`). Any other, as in `Wolverine Origins 41`, counts only
where the directory holds an issue of the same title with a number of that kind,
so a lone `Catch 22` is a book like any other. A subtitle may follow either kind
(`Blueberry 10 - General Golden Mane`). A file named by a chapter, a volume
(`Mob Psycho 100 - v01`), a range (`504-507`) or a year alone is no issue, and nor
is one whose volume a rule of yours gives. One beside the issues that gives no
number is a book titled by its file's name.

**Each directory of issues is a series,** also one named like a volume, and the
`v1` before an issue's number is its run's, not a volume. So
`Daredevil v1 (1964-1998)` and `Daredevil v2 (1998-2009)` are two series. A
directory named only `One Shots`, `Annuals`, `Specials` or `v1` takes the name
above it too: `Batman/One Shots` is `Batman - One Shots`. Volume directories that
cut one story, as `Naruto/Naruto v01/Naruto 001.cbz` does, stay in the series
above them where that has the same title and no number is in two of them.

**Order.** A series lists its volumes first, then its issues by number: those of
the title with the most issues, then the others by name, so annuals follow their
run. Where more than half the files of a directory open with a reading-order
number (`01 Uncanny X-Men 346`, `02 Generation X 029`), that is the order. Files
with neither kind of number come last.

**The next issue.** Continue and the end of an issue offer the next one of the
same title, or the next in the reading order. They never go from a run to its
annuals, and after the last issue they offer nothing. Once you have read any of
the run, Continue goes on with that, even where you read an annual last. The end
of an annual still leads to the next annual.

**Variant covers.** Two files that would have the same title, such as two covers
of `Aquaman 012`, are both listed, each under its file's name. After either, the
next offered is issue 13.

**Joining a run kept in several directories.** Add a rule that matches its files
and names their series, as for the runs of volumes above: of kind `regex`, on the
`name`, the pattern `^Uncanny X-Men [0-9]` with `set_series` `Uncanny X-Men`. The
joined series is ordered by title and number, so join only directories whose
numbers go on from one another. Two runs that both start at 1 would be mixed
together, and Continue would take their first issues for two covers of one.

**Turning it off.** Issues are read by the default rule of kind `builtin-issue`,
which you can turn off in the [rule editor](#the-rule-editor). A `v1` is then a
volume wherever it stands, so all the issues of such a run are volume 1 and one of
them hides the rest. Turn it on, and the issues are back with their readers'
places. The scan report counts them under "Comic issues".

## The Libraries screen

The Libraries screen, at `/config/libraries`, is an admin-only settings area
beside the library, where a library is made, renamed, scanned and removed from
the browser rather than a terminal, and so is each directory in it;
`/config/roots` lands there, and so does a bare `/config`. It is a table of
the libraries, where a row opens that library's page, at its name
(`/config/libraries/<name>`), and a directory of a library has a page of its
own beneath it, which a wide screen draws beside the library's.

A library is made on `/config/new-library` from a name and one directory,
typed or found with the directory browser, which lists only beneath the
directories the server was started with (`--dirs`, or `TAIYAKU_DIRS`); more
directories are added on the library's page. A refusal — a name already taken,
a name no address could hold (`.` or `..`), a directory inside another of the
same library, a path that cannot be read — is drawn as the server's own
sentence. A directory another library already holds is not refused: adding it,
or making a library from it, links it, and it keeps the settings it has there,
which both libraries then share, as they share its scans. Its page says which
other libraries hold it.

Removing a library or a directory states what it will take — works, reading
positions, notes — and offers no confirm button at all until those counts have
arrived, and names any account the removal leaves seeing no library. A
directory another library holds has two removals: one from this library alone,
which deletes nothing and, like Move below, is refused while a scan is queued
in this library, or while a scan, a rule save, a stamp, a move or another such
removal is running, and **Remove this directory**, from every library that
holds it; removing a library leaves such a directory to the libraries that
still hold it.

A directory's page has **Move…**, to another library or a new one: a move
takes the directory out of this library and puts it in the other, and changes
nothing else, so before it offers the move it names the accounts that will
gain and lose sight of the directory or a directory inside it, and it refuses
a move while a scan is queued in either library, or while a scan, a rule save,
a stamp, another move or a removal from a library is running. A library that
already holds the directory is not offered.

**Scan library** on a library walks in turn each directory the library shows —
its own, and each nested in one of them that its walk would reach, each by its
own rules — and derives once. While the server runs a scan, whether the
schedule, another tab or this page started it, the Libraries table, the
library's page and the directory's page show the step it is in with the count
the server keeps for it — files found, entries read, bytes hashed, works
written — and the reader's view of an empty library it holds says it is
scanning.

**Scan library**, and each held directory's **Scan directory**, reads
**Cancel** then: Cancel stops the whole scan after the file it is on, or the
listing it is in, keeps what it has hashed and written, and pauses each of its
directories, which the schedule then passes over, its setting unchanged, and
whose page says "Paused until Scan is pressed" and since when, until a press
of Scan directory or Scan library, or a `library scan` from the host, covers
it. Until then every other scan, a rules preview or save and a removal of
another directory or library hash none of its files and read it as its works
last held it: a change to a file they hold waits for the Scan, and so does any
other file that would join a work unless its bytes are ones they already hold
there. Its works can still change: a folder volume's page count follows its
folder, a rules save regroups them by the new rules, and another directory's
file can join one of them. After an upgrade to this version, a copy there of
another directory's file that a walk found changed before the upgrade can take
its work out of the directory's library until the Scan.

A scan started from the screen reports both halves of what it did in full: the
walk and the derivation, every field (a walk's **Taken over** only when it is
not zero), with what it *could not* do listed before what it did, and an empty
list drawn as `0` rather than left out — so "nothing was unreadable this time"
cannot be mistaken for "this version does not say".

## Scan schedules

The server scans each directory when it starts, unless its schedule is Off,
and again on its schedule, which the directory's page sets: Automatic, every
15 minutes; Every, at least 5 minutes; or Off, only when Scan directory or
Scan library is pressed. A directory a Cancel paused is passed over by both
until Scan is pressed. A choice is saved at once. Every saves the last Every
interval the page has read or saved, at least 5 minutes, or 24 hours where
there is none, and the count and unit beside it change that. A directory added
on Configuration → Libraries, which no other library holds, starts its first
scan at the scheduler's next tick, within about 30 seconds of the add, unless
it was added Off (below); while another scan runs, it reads `waiting` until
its turn.

To set a new directory's edition key or patterns on its page before its first
scan, tick "Don’t scan yet (schedule Off)" as you add it, on New library or
with Add directory…. It is then added with its schedule Off, so the server
scans it only when Scan directory or Scan library is pressed, and it stays Off
after that press until its schedule is changed. A host `library scan` follows
no schedule, and walks an Off directory as it walks any other it reaches. A
directory another library already holds keeps the schedule it shares, ticked
or not.

Changing a directory's exclude patterns can change which pages a book that is a
directory of images holds; where it does, a pair you accepted or dismissed for
that book, or a Split you made on it, stops counting at the next scan, and its
new pages are matched afresh.

Giving a directory another edition key after its first scan, or adding a rule
that sets one, moves its files to that key at the next scan or, for a rule, when
the rule editor saves it. The edition they leave goes once all its files have
moved, and stays while it keeps some. Either way the places and notes on the files
that moved follow the page they were on. A place or a note that names no page, or a
page of a file replaced since, is kept under the old key, and shows again if that key
comes back, unless the reader has a newer place by then. So is one whose file is now
shown only in a library its reader was not given.

Where another library's directory of the same book already has that key, its file can
become an edition of its own beside the one that moved there. The places on it stay
under the key. A reader who was given both libraries then opens the file that moved
there, and one who was given only the other library opens the book without their
place.

A reader with a place under both keys sees the newer one, also after the key is
changed back, and the older is kept under the other key. Where that key's
edition stays, the older place can open a wrong page there, and reading on in
that edition replaces it. If the volume later joins another series that has that
volume too, the older is dropped.

Changing a key back brings places, finished marks and notes back to their own
pages, also where other files of the same book keep that key, by their directory's
key or by a rule. The title does not always come back: the book can keep the title of
those other files, and open at them for a reader with no place in it.

Places and notes go along in the same way where a file is moved on disk to a
directory with another key, and a chapter's also where it is moved to another
library's directory. If that directory has the key the place is under, the place goes
along for a reader who was not given that library too, and they cannot open it until
the file is moved back or they are given that library.

Where the new key shows another copy of the volume, and the book had that key before
the change or another directory's files are under it too, the moved file becomes a
spare: the old edition goes, and places and notes on it are kept under the old key.
Where the old edition stays for its other files, they stay in it and open another
page there. They are on their own page again once the file is shown, by giving the old
key back or by taking the other copy away. It is the same whether a directory or a
rule gives the key, also for two copies in one directory. In a chapter edition only
those on a chapter that becomes a spare of a copy there that its own pages were
matched with wait so; those on its other chapters follow their pages.

Those on the moved file follow it where the change brings the key to the book, for
one directory's files alone, as when a scan that moves a directory's volume to it
also finds a better copy in that directory, and where a chapter becomes a spare only
because a volume prints it on the same pages as the chapter shown. Each place and
note on the file that became a spare then opens the same page number of the copy
shown, where the note is marked as no longer on its page, and those on the edition's
other files follow their pages. Places and notes on a volume or a chapter of a title
split into runs follow to the copy shown too, and are back on its file once it has
its old key. Where a library shows each copy as an edition of its own, they stay on
the file, in that edition. So they do without that setting where a library that
holds the file does not hold the copy shown: a volume is then an edition of its own,
and a chapter stays shown beside that copy.

Where all its files take one key that no other edition of the book has, a reader
with no place in the book opens the same files as before, and its book pins hold.

The old edition stays beside the new one, showing its files twice, and readers'
places and notes stay on it, while it holds something set by hand: a label,
language, kind or cover, credits or credit pages, a chapter number, an
alignment, a book pin or ground truth. A work's hub, the edition its pins are
counted in, also stays while any of its editions is pinned, where its files went
to several keys, or are shown under one that holds another file too. Clear it
and scan again, and the edition goes. It also stays on a work that has a
`taiyaku.json`, or where one of its files could not be placed or, for a volume,
went to another work. The scan report counts such editions as Editions kept.
Unless one of its files could not be placed, such an edition goes all the same
once another becomes a spare, with what was set by hand on it. Where a later
scan does that by finding a better copy of its volume under the new key, or of
one of its chapters matched to it by its pages, places and notes on the file
that became a spare are kept under the old key and open nothing, until the
better copy is taken away or the old key given back. Those on files still shown
follow their pages. So do those on a chapter that became a spare only because a
volume prints it on the same pages as the one shown. Those on a volume whose
file went to another work wait too. A chapter entry's edition goes once all its
chapters are shown elsewhere, though one whose entry is counted under Works
unfolded can stay, and is not counted as kept. Where an entry's chapters all
leave it for several other works in one scan, its edition goes even so, with
what was set by hand on it, also on a work that has a `taiyaku.json`. Places and
notes follow their pages. Where the chapters changed key too, and the edition
held something set by hand or its work has a `taiyaku.json`, only those on a
chapter that one edition of the same series shows do, and a place only where the
reader has none there yet; the others wait under the old key.

The scan report counts the places and notes an update moved, and under **Reading
positions and notes left waiting** those it looked at and could not take to their
page. Not every one that waits is counted.

## Matching editions by page content

**Each library with matching on also matches editions by what their pages
show.** A library's page has a **Match editions by page content** box, under
Matching, ticked unless someone unticks it. When a scan the server runs ends
without a Cancel, when the server starts, and when the box is ticked, a
background pass reads the pages of each file in a directory a ticked library
holds, unless the directory is paused, and stores a fingerprint of every page:
newest files first, a file and its copies once, and a file stored whole not
again unless a later version fingerprints pages another way. It runs at the
lowest priority, `nice 19` and the idle I/O class, and before each file it
waits while a scan or another library job (a rule save, a stamp, a move or a
removal from a library) runs, or while a page, a book or a download has been
sent to a reader in the last 30 seconds. While it runs, the Libraries table,
and the page of each ticked library, show a line such as "Fingerprinting pages
· 120 of 2,097 files" with a **Cancel**. Cancel stops this pass and keeps what
it has stored, and the next scan that ends without a Cancel, scheduled or
pressed, starts a pass that carries on from there. Unticking the box is the
lasting stop: the pass starts no new file that only that library holds, and
the fingerprints already stored are kept.

### Joining volumes whose pages match

**Volumes whose pages match become editions of one work.** When the
fingerprint pass ends without a Cancel, a second pass looks up each file it
has not looked up before among the files a library with matching on reaches
with it, scores it page by page against its three likeliest partners, and
keeps each pair scoring 0.6 or more. While it runs, the same pages show a line
such as "Matching editions · 30 of 363" with a **Cancel**, which keeps what
the pass has scored for the next pass to carry on from. Where a pair scores
0.87 or more, the derive that follows puts the two volumes in one work, each
file keeping its own edition key, so a Japanese volume and its English
release become two editions of one volume that ⇄ swaps between, and the reading
positions and notes kept on the edition that moves go with it. A file takes
part only when it is the only file of its edition, in a work with a volume
number, with every page read; a pair joins only where its two edition keys
differ and one library with matching on reaches both files. A file is not
moved where a rule's literal `set_series` set its series, or an administrator
set its title, volume or series by hand. Unticking the box undoes that
library's joins at the next derive and keeps the scores, and any decision made
on them.

A pair shown as 0.65 or more, but under 0.87, joins nothing by itself. Where the
two files are not in one volume yet and an accept could join them, it waits
under [Align suggestions](#align-suggestions) for an administrator. Once
accepted, it joins as a pair at 0.87 does, by the same rules. Two files with one
edition key, series name and volume number become copies of one edition instead.

After accepting a proposal, you may also see **Library · Matching editions**
in the web app. Its counts describe the library-wide comparison pass, not
the volumes in the proposal. A [proposal update](#proposals) applies the
saved rule to files already recorded in the store and respects the library's
matching settings.

### Taking a join apart

**An administrator can take a join apart and curate copies and chapters.** On a
volume's `i` panel (in its series or on the library's Continue strip), the panel
keeps quick actions — title editing, stamping, custom cover controls and the
alignment summary — and offers administrators **Chapters & copies →**, which
opens the work's curation page (`/works/<slug>`). Readers see neither that link
nor the curation page.

On `/works/<slug>`, each volume edition joined by content shows its key and
"matched by content · 0.93" with **Split…**. One that an accepted suggestion
joined says so: "matched by content · 0.74 · accepted". Confirming a Split
splits every pair, at the bar or accepted, between that file and the work's
other files, derives at once, and puts the file back where its own name puts it,
unless another such pair joins it to a volume on another work. Both works'
curation pages then show "kept apart from …" with **Undo**, which takes back the
whole Split, every pair it set apart, and derives once; where one Split kept a
volume apart from several, one line names them all, with one Undo. Two editions
that names already put in one work join nothing, so they carry no mark and no
Split.

An accepted join can be taken back in two ways. **Split…** keeps the two files
apart through later scans, and its **Undo** joins them again, still accepted.
**Undo accept**, in the **Align** tab under **Accepted**, withdraws the decision:
the next library update puts the files back, and the pair is open again. A pair
that is split is in no list of the Align tab, so undo the Split first.

Where a volume or chapter edition has spares, `/works/<slug>` lists them under
the edition or chapter with **Automatic** and per-copy radio buttons (a
volume's own file stays shown over any chapter filed as its spare). Clicking any
copy's thumbnail opens the Page Inspector so an administrator can page through
it at inspection size before picking.

### Placing and splitting chapters

**An administrator can split a page-placed chapter back to its entry or place a
chapter into a volume by hand.** On `/works/<slug>`:

- **Split…** on a chapter placed by its pages (or on a copy follower anchored
  through its set) splits every anchoring volume pair between that chapter's
  copy set and that volume's files, derives at once, and returns the chapter and
  its unheld copy followers to their chapter entry (unless their names put them
  elsewhere). Both the volume and the chapter entry show "kept apart from …" with
  **Undo**. A chapter with copies by its pages takes them all with it: each
  copy of those pages goes back to the series page as an extra of its own.
  Where chapters were folded that are not one chapter, **Split…** the set, then
  **Put in a volume…** the one that belongs there.
- **Put in a volume…** on a chapter line opens a type-to-filter combobox
  (`Search volumes…`, matching series, volume tag, number, and title with
  keyboard navigation) that places that chapter by its content digest into any
  single-volume work in the same or another series (excluding chapter entries,
  volume ranges, and between-volume works), overriding name joins, page
  anchors, held-series rules and earlier Splits on that volume, with **Undo**
  to remove the hand placement. Unanchored copies in its copy set follow into
  the target volume when libraries allow, and if the target volume later
  disappears the placement stays dormant until it returns. The scan report
  counts these under "Chapters placed in a volume by hand".
- **Between-volume extras and ranges:** unplaced extra chapters (`Extra N`) and
  chapter ranges (`Chapters N–M`) whose nearest sibling below (or above, when
  none sits below) in the same directory and series is placed in a single volume
  are listed as works of their own immediately after that sibling (or before it
  when none sits below), in series order and **Continue**,
  while keeping plain single chapters and numberless chapters in the chapter
  entry. They never stand as the series cover while a regular volume has art,
  keep their own reading state across derives, allow **Put in a volume…** and
  chapter-copy picks on `/works/<slug>` without showing `"Found by its name"`,
  and are counted in the scan report under "Extras and ranges listed between
  volumes".
- **Read** stands beside an edition that has a spare copy or holds chapters,
  and on each chapter line. It opens the reader on that edition, at your place
  in it, or at its first page if you have none there. On a chapter line it opens
  at the cumulative page where that chapter starts. A book's edition opens in the
  book reader, by the same rule: at your place in it, or at its start.

### Alignments a scan writes

A volume with two or more editions shows "No alignment recorded." in its panel
until an alignment is recorded between them. A scan aligns two editions of a
volume itself when the match pass scored their files at or above the bar (0.87),
or an administrator accepted the pair, whether the editions joined by content or
by name. Each file must be the only file of its edition and read whole, the two
editions' keys must differ, a library with matching on must reach both, and an
administrator must not have split them. A scan also aligns a volume edition with
an edition of chapters placed in that volume by their pages under a key of their
own, from each anchored chapter's paired runs offset into both editions,
whenever the volume edition shows the volume file an anchor paired with
(including a multi-file volume edition). A scan writes no alignment where a
person has corrected the pair by hand, and replaces one `taiyaku align --write`
stored for the same pair. Where an edition's page count is no longer the one the
pass compared — or, for a placed chapter, where its pair's page counts disagree
with either file's, its runs fall out of bounds or overlap an earlier chapter's
runs on either side, or no edition shows its volume file — the scan writes no
alignment (or skips that chapter's runs) and counts it under "Alignments not
written for volumes joined by content", a row that counts volume pairs joined
by name and placed chapters too. A chapter that followed an anchored copy into
the chapter edition has no volume pair of its own, so where it is the shown
copy its pages are aligned through that copy: each page goes to the anchored
copy's page the copy pair linking them found, and on to the volume page that
copy's own pair found (through each copy in turn, where the follower links to
the anchored copy only through another). The same checks hold, and the copy
pairs must count each copy's pages alike. A follower shown in one edition
with an anchored copy of its chapter adds nothing there, and of two followers of
one chapter shown together without such a copy, only the first is aligned. Any
other pair — such as two volume editions scored below the bar and not accepted,
chapter files joined to a volume by name rather than placed by their pages,
chapters placed by hand without a volume pair at the bar, two volume editions
where either holds several files, or a pair in a library where matching is off —
is aligned with `taiyaku align`.
A scan's alignment is in whole pages: where one edition holds a spread as one
image and the other as two pages, that stretch is left unpaired, so a Japanese
edition made of spreads is aligned only in fragments. A scan detects joined
spreads from page sizes for CBZ, CBR and PDF archives — not for directories of
loose images — cuts a solver alignment wherever only one side flags a spread,
and withholds conflicting scanned spread flags from the two editions a hand-made
alignment names so that alignment keeps pairing the same pages.

## Rules

```sh
taiyaku library rules > rules.json
taiyaku library rules --import rules.json
```

`library rules` prints what decides, as JSON — derivation's input, not its
output: edit it and import it back to change how paths become series,
editions, volumes and chapters, then scan again to apply it. The file must use
the rule kinds the build prints, so a file from another version may need a kind
changed: a refused import lists the kinds this build reads. Nothing here is
hidden in code; the seeded rules are ordinary rows, written once per database
by the migrations and scoped to every root, not seeded per root by a scan.

An import replaces the whole list. A file exported before taiyaku read
[comic issues](#comic-issues) has no `builtin-issue` rule, so importing it turns
them off. To keep them, copy that rule into the file from a fresh export first, or
add a rule of that kind in the rule editor afterwards.

## Proposals

The web app's **More → Proposals** inbox shows an administrator suggestions
from the library, such as a colour edition that may belong with another
series. The badge counts open proposals at or above the usual score
threshold, and open [align suggestions](#align-suggestions), regardless of the
filters in the inbox. The badge and any open inbox refresh after a scan
(including a CLI scan) or a library update. An open proposal is left out while a
series it names has no book in the library, and is back once the series has one.
Nobody is asked whether one series is an edition of another while either shows
[comic issues](#comic-issues).

1. Expand a proposal in **Open** to compare the two sides. Review or edit
   the suggested rule and wait for the preview to finish. It estimates what
   the current rule would do; the server checks the rule again when you
   press **Accept**.
2. Press **Accept**. Once the server saves the rule, the proposal leaves
   **Open**. The server queues a library update using files it has already
   scanned. This works with the scan schedule **Off**, and you can leave
   Proposals while the update runs.
3. Follow the status while browsing the library. It says when decisions
   are waiting, when the server is applying edition changes, and when the
   library has updated. Several decisions can share one update, and one
   decision can answer several proposals. To see whether a particular
   volume joined, open its series and check the volume's editions.

If the update fails, the rule is still saved. Select **View update report**
in **Proposals** for the latest failure or warning, including whether the
catalog could not be refreshed or library metadata could not be written.
Use **Retry** there if offered; it reruns the update with the current rules
and does not accept the proposal again.

### Align suggestions

The **Align** tab lists each pair of volume files scored from V 0.65 up to the
bar (0.87) that is not in one volume yet and that an accept could join. The
badge counts them with the proposals; **All** lists the proposals alone and says
how many align suggestions there are.

A pair in that range is left out of **Open** where:

- the two files are in one volume already;
- both have the same edition key, but their names and your rules give them
  different series or volumes;
- no one library with matching on reaches both files;
- either file has no series or no volume number, or has one only because it was
  set by hand;
- either file is one of several that make up its edition, is filed as a chapter,
  is in two editions, or has a page that could not be read;
- either file holds a range of volumes and the other does not hold the same
  range;
- a Split has set that pair apart, or you have accepted or dismissed it.

A pair with something else in its way, such as a taken edition key, is listed
and marked, as below.

Expand a row to see some of the pages that pair, side by side, and what
accepting would change. Select a page to open it whole.

- **Accept** puts the two files in one volume. It can be pressed once the row
  has worked out that a file would move. Other files can move with them, and the
  row lists each. The server records the decision and queues a library update,
  as it does for a proposal. The row names where the files end up; now and then
  they are all there only after a second update, such as the next scan's. Beside
  another joined pair, an accept can also make every later update move files
  again. The row then says "Accepting would make library updates keep moving these
  files." and Accept cannot be pressed.
- **Dismiss** takes the pair off **Open** and changes nothing in the library.
  A later scan that scores the pair at the bar still joins it.
- **Undo accept**, on a row under **Accepted**, takes the decision back, and a
  library update puts the files back where their names and the library's other
  matches put them. Each accepted row says whether it is in effect.
- **Reopen**, on a row under **Dismissed**, puts the pair back in **Open**.

To keep two joined volumes apart through later scans, use **Split…** on the
volume's page instead ([Taking a join apart](#taking-a-join-apart)).

A reader's place and notes go with the file they were made on, both ways. There
are exceptions, where they stay with the volume and open the file that is there
now. If a reader has a place in both files, one of the two can be lost.

- The file is missing from the disk, or its contents have changed, when an update
  gives its place in a volume to another file.
- The place was saved without its page, as some old ones were.
- The update was cancelled, or the server stopped, before it had put every file in
  its volume.
- Two volumes show the same file, byte for byte, or already hold the same note.

A rule can give one file another edition key in the same update that joins another
file under its old key. Where both files are shown, places and notes still go with
the file they were made on, but of a reader's places in both files only the newer
is kept.

A place can also stay behind because another place of the same reader could not
follow its file.

An accept can also leave a volume with no file, and places and notes saved in it
then open nothing. Undo accept usually brings them back. The opened row names
such a volume before you accept, and so does `--accept` in a terminal. A later
update, or the undo itself, can leave a volume like that without a notice.

The row does not say what an accept does to ⇄. It can pair fewer pages than
before, or none, where another file now stands for an edition, or where one
edition holds each spread as one image. After the update, swap on a few pages of
each volume that changed. The same goes for the second rule below.

A row an accept cannot apply says so under its V, for example "cannot apply:
edition key taken". While a new or changed file has still to be read, a series
has still to be renamed for its run, or copies of a volume the row leads to have
still to be compared, the row may not say so yet; opening it does. Open such a row to see what blocks it. Where an edition
key is taken, it names the volume that already has an edition under that key and
the file showing it, and the volume that would be a second, each linked to its
page. Three ways out follow:

1. **A different edition.** **Make a rule…** opens **Configuration → Rules**
   with a rule filled in that gives the moving file an edition key of its own,
   one no volume the rule touches has yet. Check the preview there and press
   **Save**. The file moves to that key, and the row can then be accepted,
   unless something else keeps the files apart. Where the
   old edition stays because something was set by hand on it, the file is in two
   editions and its row is on no list until that is cleared and the library has
   updated. With the old key free, a file the rule matches can also move by
   itself to a volume it matches better than the one it was joined to, and its
   old edition then stays behind on the volume it left. A pair you accepted
   gives way only to another you accepted. Where the title is split into runs
   ([How a scan finds a series](#how-a-scan-finds-a-series)), the new key can end
   the split, and the row says so: "This rule makes the runs of X-Force one series
   again." Two books of one number then show as two editions of one volume. That
   is right only where the split was wrong, as for a translation from another year.
   Deleting the rule splits the title again, but the file can then stay in both
   runs.
2. **Another copy of the same edition.** **Make a rule…** fills in a rule
   giving the moving file the other volume's series instead, so it becomes a
   copy of that edition. The rule sets the series as file names give it; the
   row shows the title you see elsewhere, which may have been corrected.
3. **Neither.** Press **Dismiss** on the row.

Both rules match the same files, and the row names what they match. That is
the moving file's directory where every file in it, and in the directories
below it, is of that series and edition. Where the directory also holds the
other volume, another series or another edition, or one file of an edition
that has more files elsewhere, it is the file's own path: such a rule covers
that one file.

A rule names its directory or its file by path, so it stops applying once that
is renamed. After the first way the volume can then show the file twice, under
the key the rule gave it and under its old one, and the pair is on no list.
Change the rule's pattern whenever you change the name.

A way whose rule would not do what it says is not offered, and the row says
why:

- No rule is offered where nothing matches that edition's files and no others,
  for example an edition with files in two directories.
- The second is not offered where the two files' names give different volumes,
  where the file holding the key has a name that gives another series or volume
  than the one it is in, or where a value set by hand holds the moving file.
- Nor is the second offered where its rule would take a volume apart: where a
  join put the moving file in its volume, or the volume holds a file the rule
  does not match. The same goes for every other file in a directory the rule
  matches.
- Nor is it offered where its rule would move a file it does not match out of
  the volume it is in, for example one that a join, or the directory it is in,
  put there. While a new or changed file has still to be read this is not known,
  so the second waits: open the row again once the library has updated.

Where only another file in the directory is in the way, you can write a rule for
the one file by hand: use its path as the pattern, and check the preview.

The row also says how many other open rows are refused for a file in the same
directory. That is a count of the list, not a promise that one rule clears
them all: check them after the rule is saved and the library has updated.

A row held by a rule, by a value an administrator set by hand, by a Split or
because its file is one part of a copy in several files names what holds it
and links to it: the rule, the volume, or the volumes split apart.

If someone else decides a pair while your list is open, a press on **Accept**
or **Dismiss** is refused with the reason and the list is read again. A row
opened after that, under **Open**, **Accepted** or **Dismissed**, says so and
offers **Reload the list**.

**Show larger pages**, beside the filters, draws larger page images in every
proposal and align suggestion. The choice is kept in this browser.

### From the command line

```sh
taiyaku library proposals
taiyaku library proposals --accept 3
taiyaku library proposals --dismiss 4
taiyaku library proposals --dismissed
taiyaku library proposals --reopen 4
taiyaku library proposals --accepted
taiyaku library proposals --unaccept 3
taiyaku library proposals --align
taiyaku library proposals --accept m12
taiyaku library proposals --align --accepted
taiyaku library proposals --unaccept m12
taiyaku library proposals --dismiss m13
taiyaku library proposals --align --dismissed
taiyaku library proposals --reopen m13
```

`library proposals` lists what a scan and derive proposed but did not decide —
an inbox, not an action: "this directory may be the colour edition of that
series", say.

`--accept` writes a narrow rule scoped to the proposal's own directory.
Run `taiyaku library derive` to apply it, or let a later scan apply it.
CLI acceptance does not queue the web app's background update.
`--dismiss` records "no" so it stops being asked;
`--dismissed` lists the dismissed ones and `--reopen` takes one back.
`--accepted` lists the accepted ones, and `--unaccept` undoes an accept: that
removes its rule and reopens every proposal the rule answered. The next scan
files the material as it was before the accept; a volume's edition whose file
has since gone to a work of its own stays on the work it left. Where the accept
had already moved books, a proposal opened again this way, or by deleting its
rule or importing rules, is listed again after the next scan.

`--align` lists [align suggestions](#align-suggestions) instead. Each line
gives the suggestion's id, its score and both files:

```text
m12 [align volume] V=0.74: Oshinoko v03 (ja) ⇄ Oshi no Ko v03 (en)
```

A line whose accept would be refused ends with why, for example `· cannot
apply: edition key taken`; the row in **More → Proposals** names what is in
the way.

While any is open, the list of open proposals ends with a count of them. An
id that starts with `m` names a suggestion, and the same four actions decide
it. `--accept m12` first works out what joining the two files would change. It
refuses, with the reason, if nothing would, or if the accept would make every
later library update move files again; otherwise it prints each file that will
move and records the decision.
`--unaccept m12` is **Undo accept**. As for proposals, neither queues the web
app's background update: run `taiyaku library derive` to apply it, or let a
later scan apply it. `--align --accepted` lists what was accepted and whether
each is in effect. `--dismiss m13` and `--reopen m13` do what **Dismiss** and
**Reopen** do, and `--align --dismissed` lists the dismissed ones. A Split has
no command: make and undo it on the volume's page. `--min-score` narrows
proposals only, so it is refused beside `--align`.

## Rules and roots over HTTP

The rules and the roots are reachable over HTTP too, admin-only, under
`/api/library/rules` and `/api/library/roots`. Three of those routes do
something the CLI cannot: `POST /api/library/rules/preview` answers *what a
proposed rule list would do to the whole library* — series merged, works
re-homed, works orphaned, proposals raised, which files each rule matched and
which it missed — by running the real derivation against it and rolling back,
so nothing is written; and `POST /api/library/roots/{id}/scan` starts a scan
in the server rather than at a terminal, with `GET` on the same path reporting
it. Removing a root can state what it will take — works, reading positions,
notes — before it takes them, if the caller asks first: `DELETE
.../roots/{id}?dry_run=true` runs the identical count and rolls back, so a
client can render it before sending the plain `DELETE` that actually removes
anything; sent without `?dry_run=true`, a `DELETE` reports those same counts
as it takes them, in one step.

`PUT /api/library/rules` is the third. It replaces the set and re-derives
the library in a single transaction, then reports what it actually did —
against what the preview predicted — and which accepted proposals it
reopened. `POST .../rules/import` mints fresh ids by design and so reopens
every accepted proposal whose rule it replaces: that is right for a rule
document carried in from another library and wrong for a save.

## The rule editor

The rule editor, at `/config/rules`, is the screen the whole preview mechanism
exists for. An ordered list on the left and the rule being edited beside it,
with the preview beneath both; on a narrow screen the list comes first and the
rule under it. Nothing is written until Save, and the button says what saving
will do — *apply to 71 works* — from a preview that is never stale, because
the preview re-runs on every gesture that changes the answer and on none that
do not: a field commits on blur or Enter and never while you type, since
deriving the library to answer a question about a half-typed regex costs a
third of a second to get a wrong answer. Four tabs read that preview: the
impact, the files the selected rule matched *and the ones it only just
missed*, which of the seven fields each rule decided, and any two rules that
would decide one field differently — the last carrying its count on the tab
strip, so a conflict is never hidden behind a tab nobody clicked. A rule an
accepted proposal wrote is marked, and deleting it says which proposal that
reopens before it does anything.
