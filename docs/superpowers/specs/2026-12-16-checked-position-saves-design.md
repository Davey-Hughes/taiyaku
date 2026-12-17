# Checked position saves

A place or a finish that another device left should never be replaced by a
save that did not know about it. Today a client reads the server's position
and then sends its own, and the server keeps whichever save arrives last. A
save from another device between the two is lost, and no client can close
that gap alone.

This is for someone who reads one library on several devices. The measure is
the iOS sweep's random test: of 4,954 sequences, PR 1 of that sweep still
loses 8 finishes (books) and 6 (comics) with nobody touching the reader. The
target is 0, with clocks that disagree too.

## Approaches

- **The client names each save (chosen).** Every stored position has an id,
  and a save lists the ids it knew about, by edition. A client recognises its
  own save by its id when an answer was lost, and can list saves still under
  way. It costs a column, and clients have to store ids.
- **The server numbers each position, with `If-Match` as for notes.** It
  follows what exists, but a client that lost an answer cannot tell its own
  save from another device's without a second column naming the device.
- **Compare the time, page and finish already stored.** No migration, but
  `updated` has whole seconds, and a place left and returned to looks
  unchanged.

## What davey decided

1. A save is refused if this edition's position is unknown to it, or if the
   volume's newest position is an unknown finish in another edition. A newer
   *place* in another edition does not block it.
2. After a volume is marked unread elsewhere, a waiting turn is dropped. A
   page turned in an open reader is sent again.
3. The web gets the phone's offer as a banner. The next turn or a dismissal
   keeps the web's place. If the save sent on closing is refused, the other
   device's place stands.
4. Finishing or marking a volume on the phone still replaces a newer place
   elsewhere, also when the finish was made offline. "Finishes and marks"
   below has the limits.
5. Clients that send no list are not checked and can still overwrite.
6. Three PRs: server, web, then iOS once PR 1 of the sweep has merged.
7. The two unread cases under "Known gaps" stay open.

## The protocol

`GET /api/works/{work}/progress` gains one key per position, `save`, the id
of the save that wrote it. Nothing stored is still 204.

`PUT` gains two optional keys:

```json
{ "edition": "en", "slot": 11, "save": "p1",
  "knew": { "en": ["w1"], "raw": ["r1"] } }
```

- `save`: this save's id, made by the client. A retry of the same save
  reuses it; a new place gets a new one. The client makes it unique among all
  the devices of the account, for example at random: a repeated id is answered
  as a retry, and its place is not stored. 1 to 64 characters of
  `A-Z a-z 0-9 _ -`. Without it the server makes one.
- `knew`: the ids the client knew, by edition, at most 64 in all. `{}` means
  "I know of nothing stored". **Without the key the save is not checked:** it
  replaces a place it did not know. One that sends `save` is still refused
  where it was overtaken, as "Server" says.
- A malformed `save` or `knew` is refused as a malformed body is today. It
  must not turn into an unchecked save.

A refused save answers **409** with the body a `GET` would give, or
`{"positions": []}` where nothing is stored. 412 stays with the routes whose
condition is an `If-Match` header.

An old server ignores both keys and answers 204. A position without `save` in
a `GET` shows an old server; the client then leaves `knew` out.

## Server

**Storage.** The next free migration adds `save_id` to `progress` and gives
every existing row a random id. The id names the save, so:

- Every write through `upsert_progress` stores the client's id, or a new
  random one. That covers old clients, marks, imports and `follow::mark_read`.
- `fold::move_positions` and the copy in `follow::land` name their columns, so
  both must carry `save_id`. The id goes with the row that wins.
- Renumbering a slot, re-keying a stamp and dropping stale end evidence leave
  the id alone.
- Only serve's read fills `save`. Exports do not carry it and imports ignore
  it, as with `at`.

**The check** runs after the write lock is taken and before anything is
written. It looks at the positions `GET` would show this account, read in the
same transaction, so `get_progress` and the check share one function for the
narrowing. A row the account is not shown is never judged against `knew`;
otherwise the answer could not name what was in the way, and the client would
be refused forever. An overtaken save may be refused whatever the account is
shown. That does not repeat, since the next send arrives later. With `knew`
present, in this order:

| What is stored | Answer |
|---|---|
| This edition's position has this save's own id | 204, nothing written: a retry of a save that landed |
| This edition's position is not in `knew` | 409 |
| This edition has no position and `knew` names one for it, or nothing is stored and `knew` names one in any edition | 409: it was cleared |
| The newest position is a finish in another edition, not in `knew` | 409 |
| A save or mark that arrived later is already written, and nothing is stored or the newest position is not in `knew` | 409: it was overtaken |
| Anything else | written, 204 |

- The fifth row is today's arrival order, with one change: a save that knew
  the newest position is newer than it, whichever arrived first. The recorded
  arrival must never go backwards.
- A save with `save` and no `knew` follows two rules. The first row holds for
  it: written again, a retry would move its edition ahead of a turn made since
  in another. Where a save or mark that arrived later is already written it
  gets 409, as a 204 would say that it is stored. Otherwise it is written.
- A save whose page is not found but equals the stored one (`Placed::Kept`)
  goes through the same rules and then stores only its id. Where the row names
  another page by then, it gets 409.
- A save with neither key keeps today's arrival order and its 204. On
  `Placed::Kept` it writes nothing.

Two promises for clients, each with a test:

1. 204 to a save that sent `save` means the stored position carries its id, or
   did when the save landed.
2. After a 409, a new save that lists exactly the ids in the answer is
   accepted, unless something was stored or cleared in between.

## Clients

### What counts as known

A place is known once the person has been shown it, not once the client has
read it. Otherwise the read before a send would make every save pass.

- **Opening:** the position the reader opens at, and the older ones in the
  same answer. A reader that opens somewhere else, as at a volume's end, knows
  a stored position only if it is on the screen it opens at.
- **An offer:** the offered position, once the offer is drawn.
- **Own saves:** from when they are sent. A 204 replaces the ids known for
  that edition with the confirmed one and any sent after it.
- A read in the background makes nothing known.

A turn's `knew` is fixed when the page is turned, and stored with the turn if
it has to wait. If the list would pass 64, the oldest unconfirmed ids of the
client's own go first. The lists are per account and go at sign-out.

### After a refusal

The first row that fits:

| The answer holds | What the client does |
|---|---|
| A later save of its own | Nothing; the newer place is stored |
| Another device's place in this edition, on screen here | Nothing; it stands and is known |
| Another device's place in this edition, or an unknown finish in any | Keeps it on the server, makes the offer |
| Nothing for this edition, which the save knew a position in, or nothing at all, where it knew one in any | Cleared. Open reader: a new save without the ids that are gone. Waiting turn: dropped |
| None of these | Overtaken. Sent again if it is still this device's newest place, otherwise dropped |

If the ids that are gone (this edition's, or every edition's where nothing is
stored) were all unconfirmed ones of its own, the client cannot tell a clear
from a save that never arrived, and sends again without them.

### Finishes and marks

Reaching the last page or marking a volume sends `save` without `knew`
(decision 4), on the web as on the phone. This holds until a send of it may
have arrived. A retry after that carries the `knew` of its turn, so it cannot
replace what another device did knowingly since.

A finish made offline therefore replaces a place the phone never saw. The
volume counts as finished once the phone reconnects, at the cost of a reread
begun elsewhere meanwhile. PR 1 lets the later of the two win, by two clocks.

A finish can get a 409 too, where a later save or mark was written before it.
The client then follows the table above, and what the save knew is the `knew`
of its turn.

### Web

- After a failed or empty read of the position, nothing is known: `knew` is
  `{}`.
- The banner reads "Continue from page 150", "Continue from 75%" in a book, or
  "Finished on another device. Go to the last page", as on the phone. It has a
  close button and is announced as a status, not an alert.
- While it is open nothing is sent, including a save still in the debounce.
  Going there sends nothing. Closing it sends the place on screen.
- A turn that begins after the banner is drawn closes it and is sent. So does
  moving to the next volume, with its finish. A held key or a scroll already
  under way does not count.
- For a finish in another edition, going there opens that edition's last page.
- A save refused after its reader has closed or moved to the next volume is
  dropped without a message.
- The save sent on closing lists the ids still under way, so the tab's own
  earlier save cannot cause a refusal, unless the edition has no position
  stored yet ("Known gaps").
- Two tabs on one volume count as two devices. Each sees the banner after the
  other has saved.

### iOS

- Every turn is sent with `save` and `knew`, live ones included. The ids are
  stored with the progress row, so a relaunch keeps them.
- Where the server sends ids, they replace PR 1's comparison of times and its
  list of the last 8 pages. Both stay for servers that send none.
- A row stored before the update has no ids. PR 1's comparison decides it
  once, and the position it was compared with is then known. This also keeps
  a book's exact place from being swapped for the server's rounded one.
- A refusal becomes the answer `ReaderPositionGate` already takes for a newer
  position. With no reader open, the server's place stands, the turn waits,
  and the offer comes at the next open, also after a relaunch.

## Out of scope

- Asking the server again while a reader stays on screen, or when a web tab
  comes back. The next save finds out.
- Making old apps and tabs safe.
- A message when a volume finished elsewhere is opened.
- Read marks that do not reach the phone's lists, and the phone's "Mark as
  unread", which saves page 1 as a place instead of clearing (S-3 and S-4 of
  the sweep's server check). Other devices are offered page 1 after it.

## Known gaps

- A finish made offline undoes a mark as unread.
- A waiting turn still undoes a mark as unread if the phone's whole reading of
  the volume was offline, or if its only save got no answer. Closing this
  needs a record of each clear that the server sends with the positions.
- An old turn in one edition still becomes the place a volume opens at over a
  newer place in another edition (decision 1).
- A tab closed during its first turns in an edition can stay one place behind.
  Where the save sent on closing is written before an earlier one still under
  way, that one's id in its list looks cleared. The save is refused, and the
  closed tab cannot send it again.
- From PR 1's list: the phone's finish over a newer place, a finished volume
  that opens without a message, and a place on the same screen as a waiting
  turn.

## Verification

- **Contract:** `docs/contracts/position-saves.json` holds the three bodies,
  the server's table and its rule for a save without `knew` as cases, and the
  clients' table as cases. Rust loads the first two, web and iOS the first and
  third.
- **Server:** a test for each row of the table and each writer of `progress`;
  two saves with the same `knew` at once, of which exactly one is written; a
  save without `knew` that a later save or a mark overtook, and its retry; a
  narrowed account that is neither refused over nor shown a hidden row.
- **Web:** the banner's rules above in the `jsdom` and `browser` projects, and
  a closing save after an unanswered one.
- **iOS:** the sweep's random tests with the stub server taught the check, at
  equal and at disagreeing clocks. The generator and its probes are kept with
  this task's evidence, which its handoff names. No finish may be lost with
  nobody touching the reader. Then PR 1's list of gaps, one by one.
- Each PR runs against a copy of a real library before it merges.

Each PR updates `docs/notes.md`, and the web and iOS ones the guides where they
describe the reader. The gaps above go into `docs/status.md` with the iOS PR.

## Left to the builder

The random id's form, the names of functions and modules, where the web keeps
its ids, the banner's place and look within the reader's existing styles, and
the shape of the phone's store migration.
