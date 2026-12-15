# Book reader settings, redesigned for readers

## Intent

The book reader's Settings panel reads like a debug panel. It is generated
(`web/src/Settings.tsx` via `settingsPanel.ts`'s `fieldsOf`): one section per
registered module, one control per stored preference key, labels derived from
key names, a Reset per section. For a book that is six sections: Motion
(animate, ms), Keyboard help, Text (nine controls), Layout (five), Read aloud
(rate) and Look up words (on, include earlier books). Japanese-only controls
(furigana, vertical) show for every book.

The owner wants the book reader to feel like the top reader apps (Apple
Books, Kindle): good defaults, a small set of everyday choices, and the finer
ones available but out of the way.

## Goals

- An "Aa" settings panel a general reader understands at a glance, modelled
  on Apple Books: a flat, side-docked panel that lets desktop readers see
  changes live beside the text without drilling into nested subpages.
- Size and line spacing are sliders; themes and fonts match the richness of
  the iOS reader.
- Settings that cannot apply to the book are not shown.
- Motion and Keyboard help stop being settings.
- The edition views (one edition, compare, interlinear) are a clearly
  labelled menu in the top bar, not a settings field.

## Non-goals

- The manga/page reader's settings. It keeps the generated panel until it is
  redesigned on its own.
- Removing the generated `Settings` component or `fieldsOf`: the page reader
  still uses them.

## Anti-goals

- A panel whose layout follows how preferences are stored. The layout is
  written by hand; storage keys are an implementation detail.
- A reader losing saved settings: stored keys keep their names and values
  (`book-text`, `book-layout` slices), so every saved preference still loads.

## Approaches

1. **A hand-built `BookSettings` panel for the book reader only (chosen).**
   Fixes the cause, since the layout is designed rather than derived, and
   stays inside book reading.
2. Extend the generator with groups, slider kinds, an advanced page and
   visibility rules, and describe both readers with it. Rejected: every
   design choice becomes generator metadata, and the panel keeps drifting
   back to the data's shape.
3. Hand-build both readers' panels now. Rejected: roughly double the work,
   and redesigns manga settings that were never discussed.

## The design

### Panel layout ("Aa")

Opened by the top bar's Settings button and the `s` key. On desktop
(`SIDEBAR_LAYOUT`), the panel floats to the right (or left in vertical text)
without dimming or reflowing the text so typography, theme, margin and layout
changes can be judged live; on phones it overlays the text with a scrim. The
head row keeps Account… and Close (O229: a touch reader's way to the account
panel).

The initial design sketched a two-page flow (*Main* + *More text options*),
but during implementation all controls were consolidated into one flat,
compact scrollable list so readers do not lose context switching subpages.
*(Decided during the build.)*

| Row | Control | Stores |
|---|---|---|
| Size | slider, small A to large A, 12 to 40 px | `book-text.textSize` |
| Line spacing | slider, 1.2 to 2.2 | `book-text.lineSpacing` |
| Theme | 8 swatches (5 Light, 3 Dark) | `book-text.page` |
| Font | custom live-preview `FontPicker` (12 choices) | `book-text.typeface` |
| Reading | segmented Scroll / Pages | `book-layout.paged` |
| Page transition | segmented Slide / Fade / Instant (paged only) | `book-layout.pageTransition` |
| Margins | segmented Narrow / Normal / Wide | `book-text.margins` |
| Writing direction | segmented Auto / Horizontal / Vertical (Japanese only) | `book-text.writingDirection` |
| Switches | Justify text, Indent paragraphs, Furigana (Japanese only), Chapters start on a new page, Two pages side by side | `book-text.*`, `book-layout.*` |
| Reset to defaults | resets the Aa controls, leaving edition view alone | `book-text.*`, `book-layout.{paged,twoPages,chapterBreaks,pageTransition}` |

The `=`/`+`/`-`/`0` keys keep stepping the text size; the slider shows the
result.

- **Margins:** Narrow / Normal / Wide. Real side margins on every screen,
  phones included: `book-text.margins` (`narrow` | `normal` | `wide`, default
  `normal`) sets inline padding while `columnWidth` stays as the wide-screen
  cap and leaves the panel. Scrolled, each margin grows with the text: Narrow
  `max(8px, 1em)`, Normal `max(16px, 1.5em)`, Wide `max(32px, 2.5em)`. Paged,
  the margins are 16, 32 and 64 px (with a floor of `1em`), and `bookPages.ts`
  accounts for them in page pitch across one-page, two-page and vertical modes.
- **Paged-only controls:** While Reading is Scroll, Page transition, Chapters start
  on a new page, and Two pages side by side are disabled with the reason
  "only when reading in pages". Paged, Two pages keeps its own disabled
  reasons (`twoPagesIdle`), and the top bar's Two pages toggle stays visible
  (disabled with the same reason) rather than vanishing. *(Decided during the
  build.)*
- **Japanese-only controls:** Furigana (`furigana`) and Writing direction
  (`writingDirection`: Auto / Horizontal / Vertical) are shown only when a
  shown edition's language is Japanese (`ja`, `ja-*`), pinned in
  `docs/contracts/book-japanese.json`. Where vertical cannot take effect
  (comparing, interlinear), Writing direction is disabled with a reason.
- **Reset to defaults:** resets only the fields the Aa panel shows, through
  `onReset` (`laysOutAfresh`), leaving `book-layout.mode` and
  `hideTranslation` untouched.

### Themes and fonts

- **8 shared themes (`docs/contracts/book-appearance.json`):** 5 Light —
  Paper (`paper`), Warm (`warmPaper`), Sepia (`sepia`), Sage (`sage`), Slate
  (`slate`); 3 Dark — Dusk (`dusk`), Midnight (`midnight`), Black
  (`oledBlack`, default). Every theme paints the full reader surface (text
  area, margins, bars, footnote cards) via `data-page` tokens in
  `web/src/styles/book.css`. Legacy stored values map forward cleanly.
- **12 Web typefaces (`webFonts` in `book-appearance.json`):** `Publisher`
  plus 11 locally bundled SIL OFL-1.1 `@fontsource/*` webfonts — 5 Serif
  (`Lora` default, `Literata`, `EB Garamond`, `Libre Baskerville`,
  `Source Serif 4`), 3 Sans-Serif (`Inter`, `DM Sans`,
  `Atkinson Hyperlegible`), 2 Japanese (`Shippori Mincho`,
  `Zen Kaku Gothic`), and 1 Monospace (`JetBrains Mono`) — so Linux, macOS
  and Windows render identical, distinct webfonts without depending on
  Apple-only system fonts. iOS keeps its own native Apple font catalog under
  `iosFonts` in the same contract. Legacy Web and iOS font IDs migrate to
  their Web equivalents in `drawnText`. All bundled font licences appear on
  `/about/licence`.
- **Live-preview `FontPicker`:** a custom accessible listbox button with a
  custom chevron that draws each option in its own font family, exposes both
  its label and active font name to assistive technology, and steps fonts
  live on `ArrowUp`/`ArrowDown` whether closed or open (`Escape` closes only
  the listbox back to the trigger).

### Page layout and chrome polish

- **Page transitions (`book-layout.pageTransition`):** `instant` (default),
  `slide` (smooth scroll with mid-flight snap), and `fade` (160 ms ease-out
  flow fade), matching iOS's shared contract values.
- **Desktop vertical centering:** inside `SIDEBAR_LAYOUT`, horizontal paged
  text caps height at `52rem` and centres vertically in `.book-area`, leaving
  shorter laptop and tablet viewports unshrunk.
- **Compared column bar:** `ColumnsBar` is gated on the chrome bars being
  visible, centres with compared pages, renders a styled `<select>` when
  alternate editions exist, and renders a plain label when none do.
- **Instant middle tap & dismissible notices:** tapping the middle third
  toggles bars immediately; transient reader notices can be dismissed.

### Edition views in the top bar

The top bar's "Layout" icon group's three book layouts become one labelled
menu button showing the current view ("One edition ▾"), offering One
edition, Compare editions, and Interlinear (`BOOK_LAYOUT_WORDS`). Hide
translation (`book-layout.hideTranslation`) moves into this menu, shown
while the interlinear view is on. The menu appears only when the book has
another edition, as the icons do today. Page turning and Two pages toggles
stay in the top bar.

The menu holds Hide translation as a checkbox item below the views, while the
interlinear view is on. Its button is named "Editions: One edition" (the
prefix visually hidden), so a screen reader hears what the menu is. On a
phone the title keeps a floor of 4.5rem and the button's words are cut
first, so every button stays inside the bar at 375–390 px. *(Decided during
the build.)*

### Read aloud

Read aloud gets an icon button in the top bar, just before Settings, rather
than a bottom-bar button: the bottom bar did not fit at 375–390 px. *(Decided
during the build.)* It opens a small docked panel (a new `panel` kind, with
the other panels' dismissal and focus rules) holding Play/Stop (as `r` does)
and a speed slider over `RATES`' range. A speed change while reading
restarts from the current sentence. *(Designer's call.)* Escape with focus
on the speed slider, as on a slider or radio in the Aa panel, does what
Escape does elsewhere in the panel. *(Decided during the build.)*

### Look up words

"Include earlier books" (`lookup.includeEarlierBooks`) moves into the Look
up panel. The bottom bar's Look up words toggle is unchanged. The switch is
shown only for an edition with character data (`characters: true`), the
only place earlier books are asked about; turning it asks again for the open
word's characters, so the change shows at once, and it is stored without
laying the text out afresh. *(Decided during the build.)*

### Removed from the book reader

- **Motion.** `motionModule` leaves the book reader's registry; the book
  reader animates with the module's default duration unless
  `prefers-reduced-motion: reduce` matches, in which case it does not.
- **Keyboard help.** `helpModule` stays registered for its `?` and `h` keys,
  but the book reader always shows the help button, ignoring a stored
  `enabled: false`, and lists help's own `?` and `h` keys whatever it says.
- Per-section Reset buttons and key-derived labels.

## Constraints

- Existing storage keys keep loading cleanly via forward migrations;
  `book-text.margins` and `book-layout.pageTransition` are the two new keys.
- Changes that lay the text out afresh keep the reader's place, as `change`
  and `onReset` do today (`laysOutAfresh`).
- The panel stays a modal dialog with the current dismissal rules (scrim
  press down and up, Escape, `s`, Close) and focus handling (`usePanelFocus`).
- Touch, keyboard and screen readers: every control is reachable and named;
  sliders are native range inputs with visible values.

## Left to the builder

- Exact slider ranges and steps, and the three margin paddings.
- Theme palette tokens, verified against WCAG AA and APCA contrast floors.
- The menu button's exact form in `TopBar.tsx`, as long as the page reader's
  icon group is unchanged.
- How the help-screen key list and existing tests are updated to match.
