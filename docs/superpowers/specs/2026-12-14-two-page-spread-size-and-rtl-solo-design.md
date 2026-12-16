# Two-Page Spread Sizing (O892) and RTL Unpartnered Placement (O893)

## Intent and Why

Two defects in the web comic/PDF reader's two-page mode affect every paged format (CBZ, CBR, PDF):

1. **O892:** A joined spread in two-page mode spans the full viewport width, but the reader requests one `?w=` rung for the whole mode using half the viewport width (`pageBoxLongEdge`). At 1440 × 900, spreads fetch at `w=1024` and scale up ~1.3× across the full width, softening text and line art.
2. **O893:** In right-to-left two-page reading, an unpartnered page (odd last page, page before a joined spread, or page separated by `b`) sits in the left cell (`first`), which is read second, leaving the right cell empty.

## Goals, Non-Goals, Anti-Goals

- **Goals:**
  - Fetch joined spreads in two-page mode at the full-viewport `?w=` rung (matching single-page mode at the same DPR and zoom) in both drawn cells and prefetch (preserving O110).
  - Place unpartnered pages in right-to-left two-page mode in the right cell (`second`), hiding the left cell (`first`), with consistent zoom/swap cell mapping, seam hug, annotation overlay targeting, margin tab placement, and end-of-volume observation.
- **Non-Goals:**
  - Changing single-page, scroll, or compare mode sizing (in compare mode, each edition occupies half the width, so a spread stays at the half-width rung).
  - Expanding unpartnered pages to full width.
- **Anti-Goals:**
  - Reversing the closed `wide` vs `alone` decision: an unpartnered page must keep its half-width cell so crossing it never jumps geometry.
  - Breaking `<PageView>` reconciliation (both cells must stay mounted with a valid `src` so the decode gate survives).
  - Breaking `secondCellAlone` pixel-driven visibility (a solo ↔ pair flick must not jump the visible cell before decode settles).
  - Regressing O110 (prefetch warming a different `?w=` rung than `pageAt` draws).

## Constraints

- Web-only change (TypeScript/React under `web/`); no Rust or schema changes.
- Preserve every closed two-page invariant in `docs/notes.md` (`wide` vs `alone`, two mounted `PageView`s, pixel-driven visibility, O110 prefetch URL equality).
- Local gate `scripts/check-all.sh` (including the `browser` Vitest project) must pass, and real-material checks must cover both PDFs (`Dinomania`, `spreads.pdf`, `r2l.pdf`) and CBZ manga at 1440 × 900 and 390 × 844.

## Approaches

### O892 — Spread sizing in two-page mode

- **Chosen (per-slot full-width rung for spreads):** Add an optional `wide = false` flag to `pageBoxLongEdge`, compute `spreadLongEdge` alongside `pageLongEdge` in `App.tsx` (equal to `pageLongEdge` outside `mode === 'two'`), and use `spreadLongEdge` in both `pageAt` and the prefetch effect whenever a slot belongs to a `spread: true` group.
- **Rejected — always use full width in two-page mode:** Doubles decode cost and decoded bitmap memory on ordinary two-page pairs, undoing the `pageSize.ts` resize win.
- **Rejected — resize only inside `GroupView`:** Breaks O110 prefetch cache hits and URL matching in `PageAnnotations`, `frameOf`, and `draftImage`.

### O893 — Unpartnered page cell in RTL two-page mode

- **Chosen (direction-aware hidden cell on half-width solo groups):** Keep `wide: false` and mirrored `first`/`second` slots, record `hidden?: 'first' | 'second'` on `Cells` (`'first'` for RTL solo, `'second'` for LTR solo and spreads), add `hiddenCell(target, drawn, reading)` so mid-flick transitions follow drawn pixels without jumping cells, update `cellOf` to return `'second'` for RTL solo (aligning `viewport.ts` zoom/swap, `hugForCell` → `'left-edge'`, and `tabSide` → `'right'`), hide the left cell and attach `endCell` to the visible cell in `GroupView`, and make `PageAnnotations` skip `[aria-hidden="true"]` images and re-target when `drawn` updates.
- **Rejected — expand solo pages to full width:** Reverses the closed `wide` vs `alone` flicker decision.
- **Rejected — unmount the empty cell:** Reverses the `cellsFor` reconciliation invariant and breaks `PageView`'s decode gate.

## Decided Details and Builder Scope

- Approved by owner on 2026-12-14.
- Every unpartnered page in RTL two-page mode (odd last page, page before a spread, page split by `b`, or aligned-pairing solo page) sits in the right cell (`second`), hugging the center seam (`left-edge`), symmetric with LTR's left cell (`first`) hugging `right-edge`.
- Exact helper names, test structure, and browser-test coverage are left to the implementation plan.
