/**
 * The licence texts `/about/licence` draws (`Licence.tsx`), each bundled at
 * build from the file it is, so the page cannot drift from the files that
 * ship: the repository's own `LICENSE`, each `@fontsource` package's, the
 * one vendored beside the marks subset in `styles/fonts/`, libarchive's and
 * dav1d's `COPYING` files in `licences/` from the releases the container
 * image links, and beside them the three a build with
 * PDF support carries, each copied byte for byte from the crate
 * `Cargo.lock` pins: hayro's `LICENSE-MIT` (every hayro crate's is the
 * same), `hayro-font`'s `assets/LICENSE_FOXIT` and `hayro-cmap`'s
 * `assets/LICENSE.txt`.
 *
 * **Reached only by `Licence.tsx`'s `import()`**, which puts these texts in a
 * chunk of their own. A static import of this module anywhere would put them
 * in the chunk every page loads.
 *
 * `../../LICENSE` is outside `web/`. The Dockerfile's web stage copies it to
 * where this path resolves, and `vite.config.ts`'s `server.fs.allow` names
 * it, with and without the query; its comment says why.
 */
import atkinsonHyperlegible from '@fontsource/atkinson-hyperlegible/LICENSE?raw'
import dmSans from '@fontsource/dm-sans/LICENSE?raw'
import ebGaramond from '@fontsource/eb-garamond/LICENSE?raw'
import inter from '@fontsource/inter/LICENSE?raw'
import jetbrainsMono from '@fontsource/jetbrains-mono/LICENSE?raw'
import libreBaskerville from '@fontsource/libre-baskerville/LICENSE?raw'
import literata from '@fontsource/literata/LICENSE?raw'
import lora from '@fontsource/lora/LICENSE?raw'
import shipporiMincho from '@fontsource/shippori-mincho-b1/LICENSE?raw'
import sourceSerif4 from '@fontsource/source-serif-4/LICENSE?raw'
import zenKakuGothicNew from '@fontsource/zen-kaku-gothic-new/LICENSE?raw'
import taiyaku from '../../LICENSE?raw'
import adobeCmaps from './licences/adobe-cmaps-LICENSE.txt?raw'
import dav1d from './licences/dav1d-COPYING.txt?raw'
import foxitFonts from './licences/foxit-fonts-LICENSE.txt?raw'
import hayro from './licences/hayro-LICENSE-MIT.txt?raw'
import libarchive from './licences/libarchive-COPYING.txt?raw'
import marks from './styles/fonts/OFL.txt?raw'

export {
  adobeCmaps,
  atkinsonHyperlegible,
  dav1d,
  dmSans,
  ebGaramond,
  foxitFonts,
  hayro,
  inter,
  jetbrainsMono,
  libarchive,
  libreBaskerville,
  literata,
  lora,
  marks,
  shipporiMincho,
  sourceSerif4,
  taiyaku,
  zenKakuGothicNew,
}
