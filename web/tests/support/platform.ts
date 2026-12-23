/**
 * The keys that differ between macOS and the other systems these tests run
 * on. Chromium takes its text and menu keys from the system it is on, so a
 * test that means "to the end of the field" or "the next option" asks here
 * for the keys that do it.
 */
export const ON_MAC = navigator.platform.startsWith('Mac')

/**
 * Puts the caret after the last character of a field, however many lines it
 * is drawn on, and drops any selection. On macOS `Control` with `End` does
 * nothing, and `End` alone can leave the text selected.
 */
export const TO_TEXT_END = ON_MAC
  ? '{Meta>}{ArrowDown}{/Meta}'
  : '{Control>}{End}{/Control}'

/**
 * Picks `option` in the closed `<select>` that has focus: `arrows`, or on
 * macOS, where an arrow key opens the menu and changes nothing, the first
 * letter of its label. `option` must be the only one that starts with that
 * letter.
 */
export function pickKeys(option: string, arrows: string): string {
  return ON_MAC ? option[0].toLowerCase() : arrows
}
