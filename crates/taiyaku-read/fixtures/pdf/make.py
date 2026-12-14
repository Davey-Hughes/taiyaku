#!/usr/bin/env python3
"""Makes the PDF fixtures and their manifests. No test runs it: it records how
each fixture was made. Every PDF is written by hand from the syntax up, with
the standard library only, so no published document is in the repository.

    make.py <empty output directory>

Each `<name>.pdf` gets a `<name>.pdf.manifest`, tab-separated, one fact a
line:

    sha256  <hex>                   the PDF's own bytes
    pages   <count>                 the page tree's count
    colour  <page> <rrggbb>         a flat page's colour, pages from 1
    size    <page> <width> <height> the served size, from the size rule
    pixels  <page> <count>          the pixels the page's images count
    refused page <page> <text>      that page alone is refused, with this text
    refused file <text>             the file is refused, with this text after
                                    "{path}: "

The served sizes are worked out here from the size rule in
`docs/superpowers/specs/2026-12-09-pdf-reading-design.md` §2, by a second
hand, so a test holds `pdf.rs` to the spec rather than to itself.
"""

import hashlib
import os
import struct
import sys
import zlib

# --- the size rule, written a second time -----------------------------------

FLOOR, VECTOR, CEILING = 1024, 2400, 4096


def served(box, images, paints):
    """The served (width, height) of a page whose box is `box` in points, which
    draws `images` as (pixels wide, pixels high, points wide, points high), and
    paints a visible glyph or path when `paints`."""
    width, height = box
    long_pt = max(width, height)
    image = 0
    for px_w, px_h, pt_w, pt_h in images:
        if pt_w * pt_h >= width * height / 4:
            image = max(image, round(long_pt * max(px_w / pt_w, px_h / pt_h)))
    edge = min(CEILING, max(image, VECTOR if paints else 0, FLOOR))
    short = max(1, round(edge * min(width, height) / long_pt))
    return (edge, short) if width >= height else (short, edge)


# --- writing a PDF ----------------------------------------------------------

PAD = bytes.fromhex(
    "28bf4e5e4e758a4164004e56fffa01082e2e00b6d0683e802f0ca9fe6453697a"
)


def rc4(key, data):
    s = list(range(256))
    j = 0
    for i in range(256):
        j = (j + s[i] + key[i % len(key)]) % 256
        s[i], s[j] = s[j], s[i]
    out = bytearray()
    i = j = 0
    for byte in data:
        i = (i + 1) % 256
        j = (j + s[i]) % 256
        s[i], s[j] = s[j], s[i]
        out.append(byte ^ s[(s[i] + s[j]) % 256])
    return bytes(out)


def padded(password):
    return (password.encode("latin-1") + PAD)[:32]


class Standard:
    """The Standard security handler, revision 2, 40-bit RC4 (ISO 32000-1,
    7.6.3, algorithms 2, 3 and 4)."""

    def __init__(self, user, owner, file_id):
        self.permissions = -44
        owner_key = hashlib.md5(padded(owner)).digest()[:5]
        self.owner_entry = rc4(owner_key, padded(user))
        self.key = hashlib.md5(
            padded(user)
            + self.owner_entry
            + (self.permissions & 0xFFFFFFFF).to_bytes(4, "little")
            + file_id
        ).digest()[:5]
        self.user_entry = rc4(self.key, PAD)

    def dictionary(self):
        return (
            b"<< /Filter /Standard /V 1 /R 2 /O <%s> /U <%s> /P %d >>"
            % (
                self.owner_entry.hex().encode(),
                self.user_entry.hex().encode(),
                self.permissions,
            )
        )

    def encrypt(self, number, data):
        key = hashlib.md5(
            self.key + number.to_bytes(3, "little") + (0).to_bytes(2, "little")
        ).digest()[:10]
        return rc4(key, data)


class Document:
    """Objects in the order they are written, so a file cut short loses the
    last ones. Object 1 is the catalog and 2 the page tree; both are written
    last."""

    def __init__(self):
        self.objects = []  # (number, dictionary or None, stream data or None)
        self.next = 3

    def number(self):
        number = self.next
        self.next += 1
        return number

    def add(self, number, dictionary, stream=None):
        self.objects.append((number, dictionary, stream))

    def page(self, box, content, resources=b"<< >>", extra=b"", compress=False):
        """Adds a page drawing `content`, behind `/FlateDecode` when
        `compress`, and returns its object number."""
        stream = self.number()
        if compress:
            self.add(stream, b"<< /Filter /FlateDecode >>", zlib.compress(content, 9))
        else:
            self.add(stream, b"<< >>", content)
        page = self.number()
        self.add(
            page,
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %s %s] /Resources %s"
            b" /Contents %d 0 R%s >>"
            % (num(box[0]), num(box[1]), resources, stream, extra),
        )
        return page

    def image(self, width, height, data, bits=8):
        number = self.number()
        self.add(
            number,
            b"<< /Type /XObject /Subtype /Image /Width %d /Height %d"
            b" /ColorSpace /DeviceGray /BitsPerComponent %d /Filter /FlateDecode >>"
            % (width, height, bits),
            zlib.compress(data, 9),
        )
        return number

    def flat_image(self, width, height, rgb):
        """Adds a `width` x `height` RGB image all of the colour `rgb`."""
        number = self.number()
        pixel = bytes(round(c * 255) for c in rgb)
        self.add(
            number,
            b"<< /Type /XObject /Subtype /Image /Width %d /Height %d"
            b" /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode >>"
            % (width, height),
            zlib.compress(pixel * (width * height), 9),
        )
        return number

    def bytes(self, pages, handler=None, file_id=b"taiyaku-fixture!", catalog=b""):
        """The file, its catalog holding `catalog` past its page tree."""
        self.add(
            2,
            b"<< /Type /Pages /Kids [%s] /Count %d >>"
            % (b" ".join(b"%d 0 R" % p for p in pages), len(pages)),
        )
        self.add(1, b"<< /Type /Catalog /Pages 2 0 R%s >>" % catalog)
        encrypt = None
        if handler:
            encrypt = self.number()
        out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
        offsets = {}
        for number, dictionary, stream in self.objects:
            offsets[number] = len(out)
            out += b"%d 0 obj\n" % number
            if stream is None:
                out += dictionary
            else:
                if handler:
                    stream = handler.encrypt(number, stream)
                out += dictionary[:-2] + b"/Length %d >>\nstream\n" % len(stream)
                out += stream + b"\nendstream"
            out += b"\nendobj\n"
        if handler:
            offsets[encrypt] = len(out)
            out += b"%d 0 obj\n%s\nendobj\n" % (encrypt, handler.dictionary())
        size = max(offsets) + 1
        xref = len(out)
        out += b"xref\n0 %d\n0000000000 65535 f \n" % size
        for number in range(1, size):
            out += b"%010d 00000 n \n" % offsets[number]
        out += b"trailer\n<< /Size %d /Root 1 0 R /ID [<%s> <%s>]" % (
            size,
            file_id.hex().encode(),
            file_id.hex().encode(),
        )
        if handler:
            out += b" /Encrypt %d 0 R" % encrypt
        out += b" >>\nstartxref\n%d\n%%%%EOF\n" % xref
        return bytes(out)


def num(value):
    return (b"%d" % value) if value == int(value) else (b"%g" % value)


def fill(rgb, box):
    return b"%s %s %s rg 0 0 %s %s re f\n" % (
        *(num(c) for c in rgb),
        num(box[0]),
        num(box[1]),
    )


def draw(name, pt_w, pt_h, x=0, y=0):
    return b"q %s 0 0 %s %s %s cm /%s Do Q\n" % (
        num(pt_w),
        num(pt_h),
        num(x),
        num(y),
        name,
    )


def images(**named):
    return b"<< /XObject << %s >> >>" % b" ".join(
        b"/%s %d 0 R" % (name.encode(), number) for name, number in named.items()
    )


# --- the fixtures -----------------------------------------------------------

COLOURS = [(1, 0, 0), (0, 0.5, 0), (0, 0, 1), (0.5, 0.5, 0.5), (1, 1, 0)]
COLOUR_BOX = (300, 400)


def hex_colour(rgb):
    return "".join("%02x" % round(c * 255) for c in rgb)


def colours(handler=None):
    """Five flat pages, one colour each; the fourth is grey."""
    doc = Document()
    pages = [doc.page(COLOUR_BOX, fill(rgb, COLOUR_BOX)) for rgb in COLOURS]
    facts = [("pages", len(pages))]
    for index, rgb in enumerate(COLOURS, 1):
        facts.append(("colour", index, hex_colour(rgb)))
        facts.append(("size", index, *served(COLOUR_BOX, [], True)))
    return doc.bytes(pages, handler), facts


def boxes():
    """A page turned by /Rotate, and a page cropped inside its MediaBox."""
    doc = Document()
    rotated = doc.page((200, 100), fill((1, 0, 0), (100, 100)), extra=b" /Rotate 90")
    cropped = doc.page(
        (400, 400),
        fill((0, 0, 1), (400, 400)),
        extra=b" /CropBox [100 100 300 200]",
    )
    facts = [
        ("pages", 2),
        ("size", 1, *served((100, 200), [], True)),
        ("size", 2, *served((200, 100), [], True)),
    ]
    return doc.bytes([rotated, cropped]), facts


def sizes():
    """The size rule's terms, one page each."""
    doc = Document()
    scan = doc.image(1500, 2000, bytes([128]) * (1500 * 2000))
    small = doc.image(100, 100, bytes([64]) * (100 * 100))
    box = (360, 480)
    image_only = doc.page(box, draw(b"Scan", 360, 480), images(Scan=scan))
    image_and_line = doc.page(
        box,
        draw(b"Scan", 360, 480) + b"0 0 0 RG 2 w 10 10 m 350 470 l S\n",
        images(Scan=scan),
    )
    vector_only = doc.page(box, fill((0, 0, 0), (100, 100)))
    small_image = doc.page(box, draw(b"Small", 100, 100, 20, 20), images(Small=small))
    facts = [
        ("pages", 4),
        ("size", 1, *served(box, [(1500, 2000, 360, 480)], False)),
        ("size", 2, *served(box, [(1500, 2000, 360, 480)], True)),
        ("size", 3, *served(box, [], True)),
        ("size", 4, *served(box, [(100, 100, 100, 100)], False)),
    ]
    return doc.bytes([image_only, image_and_line, vector_only, small_image]), facts


def over_cap():
    """Three pages; the second draws an image declaring 20000 x 20000 pixels,
    over the 256-megapixel cap, from a stream of a few bytes, which keeps the
    file small. hayro decodes an image at its declared size however short its
    stream, so a defect that skips the cap makes the test allocate the whole
    image before it fails."""
    doc = Document()
    box = (300, 400)
    huge = doc.number()
    doc.add(
        huge,
        b"<< /Type /XObject /Subtype /Image /Width 20000 /Height 20000"
        b" /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /FlateDecode >>",
        zlib.compress(bytes(16)),
    )
    first = doc.page(box, fill((1, 0, 0), box))
    capped = doc.page(box, draw(b"Huge", 300, 400), images(Huge=huge))
    last = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 3),
        ("colour", 1, hex_colour((1, 0, 0))),
        ("colour", 3, hex_colour((0, 0, 1))),
        (
            "refused",
            "page",
            2,
            "page 2 draws images of more than 256 megapixels, which taiyaku does not render",
        ),
    ]
    return doc.bytes([first, capped, last]), facts


FLAT_BOX = (600, 800)


def around(middle, middle_size):
    """Three pages: page 2 added by `middle(doc)`, which returns its object
    number, and served at `middle_size`; pages 1 and 3 each covered by an
    8 x 8 image of one colour, red and then blue, so a swap of pages shows,
    and each cheap to draw beside page 2."""
    doc = Document()
    facts = [("pages", 3)]
    pages = []
    for page, rgb in ((1, (1, 0, 0)), (2, None), (3, (0, 0, 1))):
        if rgb is None:
            pages.append(middle(doc))
            facts.append(("size", page, *middle_size))
            continue
        flat = doc.flat_image(8, 8, rgb)
        pages.append(doc.page(FLAT_BOX, draw(b"Flat", *FLAT_BOX), images(Flat=flat)))
        facts.append(("colour", page, hex_colour(rgb)))
        facts.append(("size", page, *served(FLAT_BOX, [(8, 8, *FLAT_BOX)], False)))
    return doc.bytes(pages), facts


def heavy():
    """Page 2 draws a 4096 x 4096 image over the whole page, under the pixel
    cap, and is served at the ceiling: a page the cap lets through that needs
    much memory to draw, for the tests of the drawing allowance."""
    box = (1000, 1000)

    def middle(doc):
        image = doc.flat_image(4096, 4096, (0, 0.5, 0))
        return doc.page(box, draw(b"Image", *box), images(Image=image))

    return around(middle, served(box, [(4096, 4096, *box)], False))


def slow():
    """Page 2's content is 5,000,000 `q Q` pairs and then one small filled
    rectangle: a page slow to draw that needs little memory, from a small
    file, for the tests of the page deadline."""
    box = (1000, 1000)

    def middle(doc):
        content = b"q Q\n" * 5_000_000 + fill((0, 0, 0), (50, 50))
        return doc.page(box, content, compress=True)

    return around(middle, served(box, [], True))


def masked(doc, entry, mask):
    """Adds a 1 x 1 image whose `entry`, `/SMask` or `/Mask`, is object
    `mask`, and returns its object number."""
    number = doc.number()
    doc.add(
        number,
        b"<< /Type /XObject /Subtype /Image /Width 1 /Height 1"
        b" /ColorSpace /DeviceGray /BitsPerComponent 8 /%s %d 0 R >>"
        % (entry, mask),
        bytes([128]),
    )
    return number


def hidden_images():
    """Pixels the cap counts that a page's own drawing does not show: an image
    whose soft mask, or whose stencil mask, declares 20000 x 20000 pixels, and
    a tiling pattern painting a separate image that size, each refused; and
    one 2000 x 2000 image drawn 70 times, 280 megapixels were each drawing
    counted, which reads, as its pixels are decoded once."""
    doc = Document()
    box = (210, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"

    def huge(extra=b""):
        number = doc.number()
        doc.add(
            number,
            b"<< /Type /XObject /Subtype /Image /Width 20000 /Height 20000"
            b"%s /BitsPerComponent 1 /Filter /FlateDecode >>"
            % (extra or b" /ColorSpace /DeviceGray"),
            zlib.compress(bytes(16)),
        )
        return number

    soft = masked(doc, b"SMask", huge())
    soft_page = doc.page(box, draw(b"Soft", *box), images(Soft=soft))

    tile = doc.image(2000, 2000, bytes(250 * 2000), bits=1)
    grid = b"".join(
        draw(b"Tile", 30, 40, 30 * column, 40 * row)
        for row in range(10)
        for column in range(7)
    )
    repeated = doc.page(box, grid, images(Tile=tile))

    pattern = doc.number()
    doc.add(
        pattern,
        b"<< /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 100 100]"
        b" /XStep 100 /YStep 100 /Resources %s >>" % images(Huge=huge()),
        draw(b"Huge", 100, 100),
    )
    tiled = doc.page(
        box,
        b"/Pattern cs /Tiles scn 0 0 %s %s re f\n" % (num(box[0]), num(box[1])),
        b"<< /Pattern << /Tiles %d 0 R >> >>" % pattern,
    )

    stencil = masked(doc, b"Mask", huge(b" /ImageMask true"))
    stencil_page = doc.page(box, draw(b"Stencil", *box), images(Stencil=stencil))

    plain = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 5),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("size", 2, *served(box, [(2000, 2000, 30, 40)], False)),
        ("refused", "page", 3, f"page 3 {refusal}"),
        ("refused", "page", 4, f"page 4 {refusal}"),
        ("colour", 5, hex_colour((0, 0, 1))),
    ]
    return doc.bytes([soft_page, repeated, tiled, stencil_page, plain]), facts


def both_keys():
    """Images whose streams declare their size twice, 1 x 1 under `/Width` and
    `/Height` and 20000 x 20000 under the short `/W` and `/H`, which hayro
    reads first: one drawn on page 1, and one the soft mask of a 1 x 1 image
    drawn on page 2, each refused. Page 3 reads."""
    doc = Document()
    box = (300, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"

    def twice():
        number = doc.number()
        doc.add(
            number,
            b"<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /W 20000 /H 20000"
            b" /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /FlateDecode >>",
            zlib.compress(bytes(16)),
        )
        return number

    drawn = doc.page(box, draw(b"Twice", *box), images(Twice=twice()))

    masked = doc.number()
    doc.add(
        masked,
        b"<< /Type /XObject /Subtype /Image /Width 1 /Height 1"
        b" /ColorSpace /DeviceGray /BitsPerComponent 8 /SMask %d 0 R >>" % twice(),
        bytes([128]),
    )
    soft = doc.page(box, draw(b"Soft", *box), images(Soft=masked))

    plain = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 3),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("colour", 3, hex_colour((0, 0, 1))),
    ]
    return doc.bytes([drawn, soft, plain]), facts


def untyped_masks():
    """Masks whose streams name no `/Subtype`, which hayro decodes as images
    all the same: a soft mask and a stencil mask, each declaring 20000 x 20000
    pixels under a 1 x 1 image, each refused. Page 3 reads."""
    doc = Document()
    box = (300, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"

    def untyped(extra):
        number = doc.number()
        doc.add(
            number,
            b"<< /Width 20000 /Height 20000%s /BitsPerComponent 1"
            b" /Filter /FlateDecode >>" % extra,
            zlib.compress(bytes(16)),
        )
        return number

    soft = masked(doc, b"SMask", untyped(b" /ColorSpace /DeviceGray"))
    soft_page = doc.page(box, draw(b"Soft", *box), images(Soft=soft))
    stencil = masked(doc, b"Mask", untyped(b" /ImageMask true"))
    stencil_page = doc.page(box, draw(b"Stencil", *box), images(Stencil=stencil))
    plain = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 3),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("colour", 3, hex_colour((0, 0, 1))),
    ]
    return doc.bytes([soft_page, stencil_page, plain]), facts


def ccitt_columns():
    """CCITT images, which hayro decodes `/Columns` wide, or 1728 wide where
    their parameters give none, however narrow `/Width` says they are: one
    1 x 20000 with 20000 columns, one 1 x 200000 with none, 345.6 megapixels
    at 1728 columns, and one drawn inline, 1 x 20000 with 20000 columns, each
    refused. Page 4 reads. Each image holds two bytes, since hayro fills the
    whole image before it decodes a row."""
    doc = Document()
    box = (300, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"

    def ccitt(height, params):
        number = doc.number()
        doc.add(
            number,
            b"<< /Type /XObject /Subtype /Image /Width 1 /Height %d"
            b" /ColorSpace /DeviceGray /BitsPerComponent 1"
            b" /Filter /CCITTFaxDecode /DecodeParms %s >>" % (height, params),
            bytes(2),
        )
        return number

    wide = ccitt(20000, b"<< /K -1 /Columns 20000 >>")
    wide_page = doc.page(box, draw(b"Wide", *box), images(Wide=wide))
    default = ccitt(200000, b"<< /K -1 >>")
    default_page = doc.page(box, draw(b"Default", *box), images(Default=default))
    inline_page = doc.page(
        box,
        b"q 300 0 0 400 0 0 cm\n"
        b"BI /W 1 /H 20000 /CS /G /BPC 1 /F [/AHx /CCF]"
        b" /DP [null << /K -1 /Columns 20000 >>] ID\n0000>\nEI\nQ\n",
    )
    plain = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 4),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("refused", "page", 3, f"page 3 {refusal}"),
        ("colour", 4, hex_colour((0, 0, 1))),
    ]
    return doc.bytes([wide_page, default_page, inline_page, plain]), facts


def hidden_inline():
    """An image drawn inline, declaring 20000 x 20000 pixels, which no stream
    the file lists holds, drawn out of the page's own sight: in a tiling
    pattern, in a Type 3 glyph, and in a soft mask that a fill, and on page 4
    a 1 x 1 image, is drawn through, each refused. Page 5 reads."""
    doc = Document()
    box = (300, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"

    pattern = doc.number()
    doc.add(
        pattern,
        b"<< /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 100 100]"
        b" /XStep 100 /YStep 100 /Resources << >> >>",
        drawn_inline(100, 100),
    )
    tiled = doc.page(
        box,
        b"/Pattern cs /Tiles scn 0 0 300 400 re f\n",
        b"<< /Pattern << /Tiles %d 0 R >> >>" % pattern,
    )

    glyph = doc.number()
    doc.add(glyph, b"<< >>", b"1000 0 d0\n" + drawn_inline(1000, 1000))
    font = doc.number()
    doc.add(
        font,
        b"<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000]"
        b" /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /a %d 0 R >>"
        b" /Encoding << /Type /Encoding /Differences [97 /a] >>"
        b" /FirstChar 97 /LastChar 97 /Widths [1000] /Resources << >> >>" % glyph,
    )
    typed = doc.page(
        box,
        b"BT /Glyphs 100 Tf 10 10 Td (a) Tj ET\n",
        b"<< /Font << /Glyphs %d 0 R >> >>" % font,
    )

    group = doc.number()
    doc.add(
        group,
        b"<< /Type /XObject /Subtype /Form /BBox [0 0 300 400]"
        b" /Group << /S /Transparency >> /Resources << >> >>",
        drawn_inline(300, 400),
    )
    masked_page = doc.page(
        box,
        b"/Masked gs 0 0 1 rg 0 0 300 400 re f\n",
        b"<< /ExtGState << /Masked << /SMask << /S /Alpha /G %d 0 R >> >> >> >>" % group,
    )

    dot = doc.image(1, 1, bytes([128]))
    masked_image = doc.page(
        box,
        b"/Masked gs " + draw(b"Dot", *box),
        b"<< /ExtGState << /Masked << /SMask << /S /Alpha /G %d 0 R >> >> >>"
        b" /XObject << /Dot %d 0 R >> >>" % (group, dot),
    )

    plain = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 5),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("refused", "page", 3, f"page 3 {refusal}"),
        ("refused", "page", 4, f"page 4 {refusal}"),
        ("colour", 5, hex_colour((0, 0, 1))),
    ]
    return doc.bytes([tiled, typed, masked_page, masked_image, plain]), facts


def drawn_inline(width, height):
    """An image drawn inline over `width` x `height` points, declaring 20000 x
    20000 pixels, which no stream the file lists holds."""
    data = zlib.compress(bytes(16)).hex().encode()
    return (
        b"q %s 0 0 %s 0 0 cm\nBI /W 20000 /H 20000 /CS /G /BPC 1 /F [/AHx /Fl] ID\n"
        b"%s>\nEI\nQ\n" % (num(width), num(height), data)
    )


def jbig2_segment(number, kind, data):
    """A JBIG2 segment of page 1 that refers to no other (ITU-T T.88)."""
    return struct.pack(">IBBBI", number, kind, 0, 1, len(data)) + data


def jbig2(width, height):
    """An embedded JBIG2 page of nothing but its page information, which gives
    its size, and its end (ITU-T T.88)."""
    information = struct.pack(">IIIIBH", width, height, 0, 0, 0, 0)
    return jbig2_segment(0, 48, information) + jbig2_segment(1, 49, b"")


# A fax's width, and the ITU-T T.4 codes of a black row that wide in
# horizontal mode: a white run of 0, then a black run of 1728, as its make-up
# code and a terminating code of 0.
FAX_WIDTH = 1728
BLACK_FAX_ROW = "001" + "00110101" + "0000001100101" + "0000110111"


def black_fax(height):
    """`height` black rows `FAX_WIDTH` wide, coded as ITU-T T.6 codes them
    (CCITT Group 4, and JBIG2's MMR): the first against the white row above
    the image, in horizontal mode; each after it as two vertical mode 0
    codes, one at each of its changing elements; then the end of the
    block."""
    bits = BLACK_FAX_ROW + "11" * (height - 1) + "000000000001" * 2
    bits += "0" * (-len(bits) % 8)
    return int(bits, 2).to_bytes(len(bits) // 8, "big")


def black_jbig2(height):
    """An embedded JBIG2 page `FAX_WIDTH` wide, white, whose one generic
    region, coded with MMR, covers it in black (ITU-T T.88)."""
    information = struct.pack(">IIIIBH", FAX_WIDTH, height, 0, 0, 0, 0)
    region = struct.pack(">IIIIBB", FAX_WIDTH, height, 0, 0, 0, 1) + black_fax(height)
    return (
        jbig2_segment(0, 48, information)
        + jbig2_segment(1, 38, region)
        + jbig2_segment(2, 49, b"")
    )


def jpx(width, height):
    """A JPEG 2000 codestream of one grey component and one tile, holding one
    empty packet (ITU-T T.800)."""
    size = struct.pack(
        ">HHIIIIIIIIHBBB", 41, 0, width, height, 0, 0, width, height, 0, 0, 1, 7, 1, 1
    )
    coding = struct.pack(">HBBHBBBBBB", 12, 0, 0, 1, 0, 0, 4, 4, 0, 1)
    quantisation = struct.pack(">HBB", 4, 0x40, 0x40)
    tile = b"\xff\x93\x00"
    start = b"\xff\x90" + struct.pack(">HHIBB", 10, 0, 12 + len(tile), 0, 1)
    return (
        b"\xff\x4f\xff\x51" + size + b"\xff\x52" + coding + b"\xff\x5c" + quantisation
        + start + tile + b"\xff\xd9"
    )


def chained_jpx(doc):
    """Adds a 10 x 10 JPEG 2000 image behind `/FlateDecode`, whose size only
    decoding would find, and returns its object number."""
    number = doc.number()
    doc.add(
        number,
        b"<< /Type /XObject /Subtype /Image /Width 10 /Height 10"
        b" /ColorSpace /DeviceGray /BitsPerComponent 8"
        b" /Filter [/FlateDecode /JPXDecode] >>",
        zlib.compress(jpx(10, 10), 9),
    )
    return number


def codestreams():
    """Images whose dictionaries say 1 x 1 and whose codestreams, which give
    the size hayro decodes them at, say 17000 x 17000, 289 megapixels: a
    JBIG2 image, a JPEG 2000 image, and a JBIG2 image behind an ASCII hex
    filter, whose size only decoding would find, each refused. Page 4
    reads."""
    doc = Document()
    box = (300, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"

    def coded(filters, bits, data):
        number = doc.number()
        doc.add(
            number,
            b"<< /Type /XObject /Subtype /Image /Width 1 /Height 1"
            b" /ColorSpace /DeviceGray /BitsPerComponent %d /Filter %s >>"
            % (bits, filters),
            data,
        )
        return number

    bilevel = coded(b"/JBIG2Decode", 1, jbig2(17000, 17000))
    wavelet = coded(b"/JPXDecode", 8, jpx(17000, 17000))
    behind = coded(
        b"[/ASCIIHexDecode /JBIG2Decode]",
        1,
        jbig2(17000, 17000).hex().encode() + b">",
    )
    pages = [
        doc.page(box, draw(b"Coded", *box), images(Coded=number))
        for number in (bilevel, wavelet, behind)
    ]
    pages.append(doc.page(box, fill((0, 0, 1), box)))
    facts = [
        ("pages", 4),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("refused", "page", 3, f"page 3 {refusal}"),
        ("colour", 4, hex_colour((0, 0, 1))),
    ]
    return doc.bytes(pages), facts


def chained_codestream():
    """A 10 x 10 JPEG 2000 image behind `/FlateDecode`, whose size only
    decoding would find, so it counts as over the cap where a page draws it:
    on page 2, and in the soft mask page 3 paints through, each refused. Page
    1 paints through a soft mask that draws no image, and reads, though the
    file holds that image."""
    doc = Document()
    box = (300, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"
    chained = chained_jpx(doc)

    def soft_masked(content, resources=b"<< >>"):
        """Resources naming `/Masked`, a luminosity soft mask whose group
        draws `content` with `resources`."""
        group = doc.number()
        doc.add(
            group,
            b"<< /Type /XObject /Subtype /Form /BBox [0 0 300 400]"
            b" /Group << /S /Transparency /CS /DeviceGray >> /Resources %s >>"
            % resources,
            content,
        )
        return (
            b"<< /ExtGState << /Masked << /SMask << /S /Luminosity /G %d 0 R >> >> >> >>"
            % group
        )

    blue = b"/Masked gs " + fill((0, 0, 1), box)
    white = doc.page(box, blue, soft_masked(fill((1, 1, 1), box)))
    drawn = doc.page(box, draw(b"Chained", *box), images(Chained=chained))
    hidden = doc.page(
        box, blue, soft_masked(draw(b"Chained", *box), images(Chained=chained))
    )
    facts = [
        ("pages", 3),
        ("colour", 1, hex_colour((0, 0, 1))),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("refused", "page", 3, f"page 3 {refusal}"),
    ]
    return doc.bytes([white, drawn, hidden]), facts


def inherited_resources():
    """A Type 3 glyph whose stream and font name no resources draws with those
    where it is shown. Each page shows it first on the page, then in a form
    whose resources give its names something else: a 1 x 1 image, then a
    JPEG 2000 image behind `/FlateDecode`, whose size only decoding would
    find (page 1); an empty form, then a form holding an image drawn inline,
    declaring 20000 x 20000 pixels (page 2). Each is refused. Page 3 reads."""
    doc = Document()
    box = (300, 400)
    refusal = "draws images of more than 256 megapixels, which taiyaku does not render"
    show = b"BT /Glyphs 100 Tf 10 10 Td (a) Tj ET\n"

    def form(content, resources=b"<< >>"):
        number = doc.number()
        doc.add(
            number,
            b"<< /Type /XObject /Subtype /Form /BBox [0 0 1000 1000] /Resources %s >>"
            % resources,
            content,
        )
        return number

    def shown_twice(program, here, there):
        """A page showing a glyph that draws `program`, first on the page,
        whose XObjects are `here`, then in a form whose XObjects are
        `there`."""
        glyph = doc.number()
        doc.add(glyph, b"<< >>", b"1000 0 d0\n" + program)
        font = doc.number()
        doc.add(
            font,
            b"<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000]"
            b" /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /a %d 0 R >>"
            b" /Encoding << /Type /Encoding /Differences [97 /a] >>"
            b" /FirstChar 97 /LastChar 97 /Widths [1000] >>" % glyph,
        )
        fonts = b"/Font << /Glyphs %d 0 R >>" % font
        outer = form(show, b"<< %s /XObject << %s >> >>" % (fonts, there))
        return doc.page(
            box,
            show + b"/Outer Do\n",
            b"<< %s /XObject << %s /Outer %d 0 R >> >>" % (fonts, here, outer),
        )

    dot = doc.image(1, 1, bytes([128]))
    chained = chained_jpx(doc)
    codestream = shown_twice(
        draw(b"Im", 1000, 1000), b"/Im %d 0 R" % dot, b"/Im %d 0 R" % chained
    )
    empty = form(b"")
    holding = form(drawn_inline(1000, 1000))
    inline = shown_twice(b"/Fm Do\n", b"/Fm %d 0 R" % empty, b"/Fm %d 0 R" % holding)
    plain = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 3),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("colour", 3, hex_colour((0, 0, 1))),
    ]
    return doc.bytes([codestream, inline, plain]), facts


def deep_nesting():
    """Fifty-two nested forms, each drawing the next and then filling a point
    square with one tiling pattern a point square too, so that hayro draws
    the page quickly should the refusal let it through. hayro nests content
    fifty deep at most, so the pattern is first met where the limit cuts it
    short, then nearer the page, where it draws what it holds: a JPEG 2000
    image behind `/FlateDecode`, whose size only decoding would find (page
    1); an image drawn inline, declaring 20000 x 20000 pixels (page 2); a
    form drawing that JPEG 2000 image (page 3). Each page comes within reach
    of the limit, and is refused for it, whatever its pattern holds. Page 4
    reads."""
    doc = Document()
    box = (300, 400)
    refusal = "nests what it draws too deeply to measure, so taiyaku does not render it"

    def form(content, resources=b"<< >>"):
        number = doc.number()
        doc.add(
            number,
            b"<< /Type /XObject /Subtype /Form /BBox [0 0 300 400] /Resources %s >>"
            % resources,
            content,
        )
        return number

    def nested(content, resources):
        """A page drawing the outermost of the forms, whose pattern draws
        `content` with `resources`."""
        pattern = doc.number()
        doc.add(
            pattern,
            b"<< /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 1 1]"
            b" /XStep 1 /YStep 1 /Resources %s >>" % resources,
            content,
        )
        inner = form(b"")
        for _ in range(52):
            inner = form(
                b"/Next Do /Pattern cs /Tiles scn 0 0 1 1 re f\n",
                b"<< /XObject << /Next %d 0 R >> /Pattern << /Tiles %d 0 R >> >>"
                % (inner, pattern),
            )
        return doc.page(box, b"/Next Do\n", images(Next=inner))

    chained = chained_jpx(doc)
    drawing = images(Chained=chained)
    codestream = nested(draw(b"Chained", 1, 1), drawing)
    inline = nested(drawn_inline(1, 1), b"<< >>")
    holding = form(draw(b"Chained", 1, 1), drawing)
    in_form = nested(b"/Holding Do\n", images(Holding=holding))
    plain = doc.page(box, fill((0, 0, 1), box))
    facts = [
        ("pages", 4),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 2, f"page 2 {refusal}"),
        ("refused", "page", 3, f"page 3 {refusal}"),
        ("colour", 4, hex_colour((0, 0, 1))),
    ]
    return doc.bytes([codestream, inline, in_form, plain]), facts


def fan_out_masks():
    """Two chains of twenty-four luminosity soft masks, each mask's group but
    the last's painting white through the next twice and the last's painting
    white. The first chain paints both times under one transform, so each
    mask is met under one of hayro's keys; the second paints under two that
    do not commute, so each meeting of a mask has a key of its own. Blue is
    painted through the first chain from inside a form (page 1) and from the
    page (page 2), and through the second from inside a form (page 3). hayro
    nests a form a level, and a soft mask and its group a level each, so on
    pages 1 and 3 the chain comes within reach of hayro's nesting limit of
    fifty levels, the least depth that does, and the page is refused; on page
    2 it stops a level short, and the page is not. Each mask is met twice for
    each meeting of the one before it, so a `measure` that interpreted every
    meeting would not finish page 2 or page 3 within the tests' timeout:
    page 2 needs each key interpreted once, and page 3, whose keys all
    differ, needs `measure` to interpret nothing more out of sight once the
    chain comes within reach.
    Either keeps page 1 short. Page 2 is not drawn by the tests: hayro draws
    each of its masks at the page's size."""
    doc = Document()
    box = (300, 400)
    masks = 24
    refusal = "nests what it draws too deeply to measure, so taiyaku does not render it"

    def chain(first, second):
        """Resources naming a new chain's first mask `/Next`. Each group but
        the last paints through the next under `first`, then `second`."""
        groups = [doc.number() for _ in range(masks)]
        states = [doc.number() for _ in range(masks)]
        for index, (group, state) in enumerate(zip(groups, states)):
            doc.add(state, b"<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>" % group)
            if index + 1 < masks:
                content = b"".join(
                    b"q " + cm + b"/Next gs " + fill((1, 1, 1), box) + b"Q\n"
                    for cm in (first, second)
                )
                resources = b"<< /ExtGState << /Next %d 0 R >> >>" % states[index + 1]
            else:
                content = fill((1, 1, 1), box)
                resources = b"<< >>"
            doc.add(
                group,
                b"<< /Type /XObject /Subtype /Form /BBox [0 0 300 400]"
                b" /Group << /S /Transparency /CS /DeviceGray >> /Resources %s >>"
                % resources,
                content,
            )
        return b"<< /ExtGState << /Next %d 0 R >> >>" % states[0]

    def in_form(masked):
        form = doc.number()
        doc.add(
            form,
            b"<< /Type /XObject /Subtype /Form /BBox [0 0 300 400] /Resources %s >>" % masked,
            blue,
        )
        return doc.page(box, b"/Form Do\n", images(Form=form))

    blue = b"/Next gs " + fill((0, 0, 1), box)
    masked = chain(b"", b"")
    deep = in_form(masked)
    shallow = doc.page(box, blue, masked)
    crossed = in_form(chain(b"0.5 0 0 0.5 0 0 cm ", b"0.5 0 0 0.5 150 0 cm "))
    facts = [
        ("pages", 3),
        ("refused", "page", 1, f"page 1 {refusal}"),
        ("refused", "page", 3, f"page 3 {refusal}"),
    ]
    return doc.bytes([deep, shallow, crossed]), facts


def coded_images():
    """A JBIG2, a JPEG 2000 and a CCITT image, each with a dictionary and data
    that agree on its size, each over a whole page: black,
    the grey of a codestream holding no coefficients, and black. Each counts
    its own size, no more, and reads at its own pixels."""
    doc = Document()
    box = (300, 400)
    fax_height = 2304

    def coded(size, bits, filters, data):
        number = doc.number()
        doc.add(
            number,
            b"<< /Type /XObject /Subtype /Image /Width %d /Height %d"
            b" /ColorSpace /DeviceGray /BitsPerComponent %d /Filter %s >>"
            % (*size, bits, filters),
            data,
        )
        return number

    fax = (FAX_WIDTH, fax_height)
    images_drawn = [
        (fax, (0, 0, 0), coded(fax, 1, b"/JBIG2Decode", black_jbig2(fax_height))),
        ((600, 800), (0.5, 0.5, 0.5), coded((600, 800), 8, b"/JPXDecode", jpx(600, 800))),
        (
            fax,
            (0, 0, 0),
            coded(
                fax,
                1,
                b"/CCITTFaxDecode /DecodeParms << /K -1 /Columns %d >>" % FAX_WIDTH,
                black_fax(fax_height),
            ),
        ),
    ]
    pages = []
    facts = [("pages", len(images_drawn))]
    for page, (size, rgb, number) in enumerate(images_drawn, 1):
        pages.append(doc.page(box, draw(b"Coded", *box), images(Coded=number)))
        facts.append(("colour", page, hex_colour(rgb)))
        facts.append(("size", page, *served(box, [(*size, *box)], False)))
        facts.append(("pixels", page, size[0] * size[1]))
    return doc.bytes(pages), facts


def no_pages():
    doc = Document()
    return doc.bytes([]), [("refused", "file", "a PDF with no pages")]


def directed(direction):
    """Three flat pages, one colour each, in a file whose catalog declares the
    reading direction `direction`, `b"R2L"` or `b"L2R"`."""
    doc = Document()
    rgbs = COLOURS[:3]
    pages = [doc.page(FLAT_BOX, fill(rgb, FLAT_BOX)) for rgb in rgbs]
    facts = [("pages", len(pages))]
    for index, rgb in enumerate(rgbs, 1):
        facts.append(("colour", index, hex_colour(rgb)))
        facts.append(("size", index, *served(FLAT_BOX, [], True)))
    preferences = b" /ViewerPreferences << /Direction /%s >>" % direction
    return doc.bytes(pages, catalog=preferences), facts


def spreads():
    """Seven flat pages, one colour each: single pages, a page twice as wide,
    one four times as wide, and one whose MediaBox is upright and which
    `/Rotate` turns to lie twice as wide, so only its box as shown flags it."""
    doc = Document()
    rgbs = COLOURS + [(0, 1, 1), (1, 0, 1)]
    single = (600, 800)
    upright = (800, 1200)
    shapes = [
        (single, 0),
        (single, 0),
        ((1200, 800), 0),
        (single, 0),
        ((2400, 800), 0),
        (upright, 90),
        (single, 0),
    ]
    pages = []
    facts = [("pages", len(shapes))]
    for index, ((media, rotate), rgb) in enumerate(zip(shapes, rgbs), 1):
        extra = b" /Rotate %d" % rotate if rotate else b""
        pages.append(doc.page(media, fill(rgb, media), extra=extra))
        shown = (media[1], media[0]) if rotate % 180 == 90 else media
        facts.append(("colour", index, hex_colour(rgb)))
        facts.append(("size", index, *served(shown, [], True)))
    return doc.bytes(pages), facts


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: make.py <empty output directory>")
    out = sys.argv[1]
    if not os.path.isdir(out) or os.listdir(out):
        sys.exit(f"not an empty directory: {out}")

    file_id = b"taiyaku-fixture!"
    colour_bytes, colour_facts = colours()
    fixtures = {
        "colours.pdf": (colour_bytes, colour_facts),
        "boxes.pdf": boxes(),
        "sizes.pdf": sizes(),
        "over-cap.pdf": over_cap(),
        "heavy.pdf": heavy(),
        "slow.pdf": slow(),
        "hidden-images.pdf": hidden_images(),
        "both-keys.pdf": both_keys(),
        "untyped-masks.pdf": untyped_masks(),
        "ccitt-columns.pdf": ccitt_columns(),
        "hidden-inline.pdf": hidden_inline(),
        "codestreams.pdf": codestreams(),
        "chained-codestream.pdf": chained_codestream(),
        "inherited-resources.pdf": inherited_resources(),
        "deep-nesting.pdf": deep_nesting(),
        "fan-out-masks.pdf": fan_out_masks(),
        "coded-images.pdf": coded_images(),
        "r2l.pdf": directed(b"R2L"),
        "l2r.pdf": directed(b"L2R"),
        "spreads.pdf": spreads(),
        # Encrypted with an empty user password: anyone may open it, and the
        # owner password only guards permissions.
        "owner-password.pdf": colours(Standard("", "owner", file_id)),
        "user-password.pdf": (
            colours(Standard("taiyaku", "owner", file_id))[0],
            [
                (
                    "refused",
                    "file",
                    "this PDF needs a password to open, and taiyaku asks for none",
                )
            ],
        ),
        # Cut after the first page: the catalog and the page tree, written
        # last, are gone, and no rebuilt cross-reference finds a root.
        "cut-short.pdf": (
            colour_bytes[: colour_bytes.index(b"5 0 obj")],
            [("refused", "file", "not a readable PDF: invalid PDF")],
        ),
        "no-pages.pdf": no_pages(),
        "not-a-pdf.pdf": (
            b"%PDF-1.4\n" + bytes((i * 37 + 11) % 256 for i in range(4096)),
            [("refused", "file", "not a readable PDF: invalid PDF")],
        ),
    }
    for name, (data, facts) in fixtures.items():
        with open(os.path.join(out, name), "wb") as f:
            f.write(data)
        lines = [f"sha256\t{hashlib.sha256(data).hexdigest()}"]
        lines += ["\t".join(str(part) for part in fact) for fact in facts]
        with open(os.path.join(out, name + ".manifest"), "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
