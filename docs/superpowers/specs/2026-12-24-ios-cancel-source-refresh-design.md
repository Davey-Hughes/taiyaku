# iOS: cancel the refresh of one OPDS source

2026-12-24. Approved by Davey the same day, with the wait of one day. For O1004. Written against main at `b8ad2602`. File names are under `clients/ios/Packages/TaiyakuKit/Sources/AppUI`.

## Intent and why

Reading a large OPDS source can take many minutes, and only editing or deleting the source stops it. A person should be able to stop one source, keep the series that have appeared, and not see the same read begin again soon after.

## Goals

1. Cancel one source's refresh in **Sources** and in the list behind the button in the corner of **Library**. Other sources are read on.
2. Series that a first read has saved stay.
3. The app leaves a cancelled source alone for a day, also after a relaunch. A refresh that the person asks for reads it at once.
4. The source's row says that the refresh was cancelled, when, and what comes next.

## Non-goals

- Going on later from where a cancelled read stopped. The next read starts from the beginning.
- One button that cancels all refreshes.
- Taiyaku sources. Their reads have no count, and their refresh is built differently.
- Reading only what changed (O1003) and reading in the background (O1005).

## Approaches

The choice was when the app may read a cancelled source by itself again.

- **A. After a day. Davey's choice.** The read stays stopped for now, and a forgotten source still catches up. A very long first read starts again the next day.
- **B. Only when the person asks.** The most predictable, but the source stays out of date until then.
- **C. At the next launch.** The simplest to explain, but iOS decides when it closes the app, so the read could be back within the hour.

To stop only the read, with no wait, does not work: a source without a record counts as due, so an unfinished first read begins again on a return to the app.

## What the person sees

- **Menu of the source in Sources.** While an OPDS source is being read, **Cancel Refresh** stands under **Refresh Catalog**. That one stays, because choosing it during an automatic refresh keeps the screen on. **Cancel Refresh** does not show while a cancelled read of the source is still ending, also when a new read waits for it, because there is nothing to cancel then; the same goes for the button in the list.
- **List behind the button in Library.** Each OPDS line has a text button, **Cancel**. An × could be taken for "hide this line". VoiceOver reads the button as "Cancel refresh of Stump", apart from the line.
- **No confirmation, and no notice in Library.** A notice about an earlier problem comes back as it was.
- **Row in Sources:** "Cancelled at 14:05. The app reads it again after a day, or when you refresh." If that was not today, the day stands there too, as in "Synced on". The line goes when the source is read again or edited.

## How it works

- **Cancelling.** A new method of `AppEnvironment` cancels the source's task in `activeOPDSRefreshes` and drops the source from `opdsRefreshesAskedFor` and `interruptedOPDSRefreshes`. It does not use `endWorkOnSource`, which also stops reading marks and EPUB caching. If nothing is being read any more, it does nothing.
- **The record.** `OPDSRefreshRecord` gets an optional time of the cancel. It has to be optional, because a stored record that does not decode takes its missed volumes with it. `isDue` is false for 24 hours from that time, and true if the time is in the future, because then the clock was set back. The next read clears it as it begins, so that a read the person asked for is not put off for a day if iOS closes the app during it. The rest of the record stays as it was.
- **Who writes it.** The cancelled read itself, as it ends, and only if a person cancelled it. A read that had already finished when the button was tapped keeps its good result, and a source edited or deleted since gets no such record.
- **First read.** The record of a cancelled first read still says that it is one, and `unfinishedFirstReads` keeps the source, so the next read shows series in batches again.
- **During the save.** Cancel works then too. The save stops at its next check, as it does for an edit, and what it has stored stays and is shown. Nothing is removed.
- **Refreshing right after a cancel.** The new read waits until the cancelled one has ended. It must not join it, because it would end with it, nor run beside it, because the older one could still write.
- **Pulling down right after a cancel.** A pull joins an earlier pull or a refresh of all that is still under way, and that has already passed over the cancelled source. After a cancel it has to read that source all the same, beside the others.

## Tests

Each is watched failing with its defect put in by hand.

- Cancelling a first read keeps its saved series and shows them, and the next read has batches.
- Cancelling a later refresh before its save changes no series, and keeps the missed volumes.
- Cancelling one of two sources lets the other finish.
- A cancelled source is not read on a return or after a relaunch within a day, also on its first read. It is read after a day, and when the clock was set back.
- The row's button, a pull on the source and a pull on all libraries read it at once, also while the cancelled read is still ending and while other sources are still being read.
- Cancelling a read that has just finished leaves its result. Editing or deleting the source right after a cancel leaves no cancelled record.
- A record stored by an earlier version still decodes.
- The row's text, today and on a later day.
- By hand on the iPhone and iPad simulators: the menu, the list with one and with several sources, and large text.

## Docs in the same PR

- `clients/ios/README.md`, "Refreshing an OPDS source" and "How far a refresh is".
- `docs/status.md`: O1004 as closed, and O1003 and O1005 as open, with the counts.

## Left to the builder

The names, how the record keeps that a read is a first read, and how a pull learns of a cancel.
