# Supported files

## Archives and page images

Members may be `.cbz`, `.zip`, any other zip-based archive whatever it is
named, or a plain directory of page images, and, in a build with the
`rar-libarchive` feature (the container image is one), a RAR archive, and, in
a build with the `pdf-hayro` feature (the container image is one too), a PDF,
whose pages are read as images. A page is an entry named `.jpg`, `.jpeg`,
`.png`, `.webp`, `.gif`, `.bmp`, `.avif`, `.tif`, `.tiff` or `.jxl` (JPEG XL).
`serve` sends a JPEG XL page to a client whose `Accept` does not name
`image/jxl` as a JPEG made from it once and cached.

The container is identified by content rather than by extension, because
extensions lie in both directions — a zip is often named `.cbr`, and a real
RAR or 7-Zip archive is often named `.cbz`. Downloads go by content too: in
every build, a member sent whole takes its type and its extension from the
format the scan found in its bytes or, where the store has no format for the
file as it is now, from a sniff of the file, so a RAR named `.cbz` is sent as
`.cbr` and a zip named `.cbr` as `.cbz`. The other formats are recognised so
the error can name the format and say to convert it, rather than reporting a
corrupt zip, and a build without `rar-libarchive` names a RAR and says it
reads none. In a build with `rar-libarchive`, `align`, `duplicates`, `credits`
and the other commands given member paths read a RAR, and a library counts,
serves and downloads RAR members as it does zips. Both refuse, naming the file
and the cause, a RAR5 archive whose end-of-archive block is missing or
followed by anything but zero bytes, or that holds an entry listed as a file
that no read gives whole (a junction, a redirection of a type libarchive does
not read, or a file whose header marks it a directory, the last of which
libarchive 3.8.11 refuses itself, with a cause of its own, where it holds
data), and any RAR that is one volume of a multi-volume set, or holds an
encrypted entry, a RAR4 file compressed by RAR 2.0 or another method
libarchive does not decode (a stored file is read whatever version wrote it),
a reference or hard link whose target is not a file listed earlier under the
name it gives or whose size is not its target's, or two files of one name. A
library scan writes the cause to standard error.

## Building with RAR and PDF

A plain `cargo build` reads no RAR and no PDF. Build the binary with the
same optional format features as the container image:

```sh
cargo build --release --locked -p taiyaku-cli --features rar-libarchive,pdf-hayro,avif-dav1d
```

`rar-libarchive` needs libarchive's development files (`libarchive-dev` and
`pkg-config` on Debian and Ubuntu, `libarchive` and `pkgconf` on Arch).
`avif-dav1d` needs dav1d 1.3.0 or newer, its development headers, and
`pkg-config` (`libdav1d-dev` on Debian and Ubuntu, `dav1d` on Arch).
It enables AVIF decoding for custom covers, JPEG thumbnails, and resizing AVIF
reader pages. Without the feature, AVIF page requests (including `?w=`) and
page-0 library covers (`?w=256`, `512`, `768`) fall back to the original AVIF
bytes.

## PDF

A PDF member downloads whole, and so does an edition of one PDF. An edition
holding a PDF beside other members downloads member by member: its whole
download is refused, though OPDS still offers that download's link, which
answers 404. A PDF whose pages could not be counted is named in the scan
report as a broken zip is, and one the machine was too busy to open is tried
again at the next scan.

How much memory open PDFs may take on a server is set by [PDF
memory](server.md#pdf-memory).

## Spreads

Joined spreads are judged from each file's page sizes when a CBZ, CBR or PDF is
scanned — not for a directory of loose images, whose walk counts pages without
opening them. In a file with no portrait page, only a page at least 1.2 times
as wide as it is tall can be a spread; a real spread among near-square pages is
still missed, since such a file's ordinary page is taken as half its median
page. Where a work holds a hand-made alignment, conflicting scanned spread
flags are withheld from the two editions it names so the alignment keeps
pairing the same pages. A `taiyaku.json` that clears a file's spreads holds
only until the next scan, which writes the scan's spreads back.
