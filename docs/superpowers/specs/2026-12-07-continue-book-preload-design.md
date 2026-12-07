# Continue ebook preload

## Intent

Move some of the wait for a large ebook off the click path when a reader signals that they are about to resume it. Continue and other library interactions must stay responsive while the book is pending or arrives.

## Approaches

- **Fetch and parse at idle.** The benchmark showed a gain when the guessed book opened, but the wrong-book fetch competed with the selected book, and speculative JSON parsing delayed library input under CPU slowdown.
- **Fetch on intent, parse on open (chosen).** Start the download from the first Continue ebook's hover or focus and reuse the response across library routes. This gives up the pre-click parse saving to protect input and limits the number of speculative requests.
- **Prepare the paged reader offscreen.** This could move layout earlier, but the browser would lay out a large hidden book while the library is in use. Keep existing paged layout and sentence interactions.

## Behavior

1. On hover or keyboard focus of the top readable Continue ebook, start one low-priority `GET /book` alongside the existing reader-code preload. Other work links retain their usual behavior. A direct open or touch tap without an earlier preload uses the normal foreground request.
2. Keep one speculative entry per tab, expiring after 30 seconds. Drain the body without decoding or parsing JSON. On open, as soon as the entry has an ETag, send a conditional request that bypasses the browser's HTTP cache. The server checks the current cookie's access and visible editions, since another tab can change the cookie. A matching 304 authorizes the speculative body once; a new 200 supplies the currently authorized body instead. The reader gets saved progress through its normal, independent read.
3. Cancel a still-speculative download on departure from its reader or when a different reader opens. Expiry, a local account change, and known book changes invalidate the entry. If there are no usable bytes, the reader can make its normal request. A foreground refusal or network failure never exposes the speculative body. A speculative 401 alone does not sign the tab out.

## Acceptance

- Intent on the eligible link starts at most one request. Repeated eligibility across library routes reuses both pending and ready entries. A matching open transfers one full body plus a conditional round trip and parses once. The conditional check can run while the speculative body is still draining. If the representation changed, use the replacement response directly and discard the old body. A competing open aborts the unused speculative fetch.
- A direct open, a failed preload, expiry, sign-out and known content changes preserve the existing read behavior. Fresh progress restores the same character, page count and spread as the control.
- Compare first painted text, library input to visible response, and a competing book open in paired browser runs. Include a simulated phone link and CPU slowdown, including input near speculative response completion. Investigate any repeatable input or competing-open slowdown before calling the change ready. Report variability and the limits of emulated hardware.
