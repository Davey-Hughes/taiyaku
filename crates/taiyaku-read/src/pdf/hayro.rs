//! The PDF backend over hayro, pure Rust: it parses from bytes it holds, and
//! draws with its own JPEG 2000, JBIG2 and CCITT decoders and font
//! rasteriser, so a build with it links nothing new from the system.

use std::collections::HashSet;

use hayro::hayro_interpret::font::{Glyph, GlyphRun};
use hayro::hayro_interpret::pattern::Pattern;
use hayro::hayro_interpret::util::TransformExt as _;
use hayro::hayro_interpret::{
    self, BlendMode, CacheKey as _, ClipPath, Context, Device, DrawMode, DrawProps, Image,
    ImageDrawProps, InterpreterCache, InterpreterSettings, Paint, SoftMask,
};
use hayro::hayro_syntax::Filter;
use hayro::hayro_syntax::object::dict::keys::{DIRECTION, VIEWER_PREFERENCES};
use hayro::hayro_syntax::object::{Array, Dict, Name, Object, Stream};
use hayro::hayro_syntax::page::Page;
use hayro::hayro_syntax::{DecryptionError, LoadPdfError, Pdf};
use hayro::kurbo::{Affine, BezPath, Rect};
use hayro::vello_cpu::{self, Pixmap, RenderContext, color::palette::css::WHITE};

use super::{Backend, Document, DrawnImage, Measure, PIXEL_CAP, Refusal};

/// hayro's version, as `Cargo.lock` pins it with `=`. A test holds the two
/// together, since the version is part of the reader signature.
pub(super) const VERSION: &str = "0.10.0";

#[derive(Debug)]
pub(crate) struct Hayro;

impl Backend for Hayro {
    fn signature(&self) -> String {
        format!("hayro-{VERSION}")
    }

    fn open(&self, bytes: Vec<u8>) -> Result<Box<dyn Document>, Refusal> {
        match Pdf::new(bytes) {
            Ok(pdf) => Ok(Box::new(Open::new(pdf))),
            // hayro tries the empty password, so a file that refuses it needs
            // a user password. One with an owner password only opens.
            Err(LoadPdfError::Decryption(DecryptionError::PasswordProtected)) => {
                Err(Refusal::Password)
            }
            Err(LoadPdfError::Decryption(e)) => Err(Refusal::Unreadable(e.to_string())),
            Err(e @ LoadPdfError::Invalid) => Err(Refusal::Unreadable(e.to_string())),
        }
    }
}

struct Open {
    pdf: Pdf,
    /// The most any one image stream in the file counts, as [`counted`]
    /// gives it, of those whose size is known.
    largest: u64,
}

impl Open {
    fn new(pdf: Pdf) -> Self {
        let mut largest = 0;
        // An image whose size only decoding would find is left out. Standing
        // in here, it would refuse every page that draws through a tiling
        // pattern, a soft mask or a Type 3 glyph, though none of them draws
        // it; a page that does draw it, in sight or not, counts it as over
        // the cap there.
        for object in pdf.objects() {
            if let Object::Stream(stream) = object
                && is_image(&stream)
                && let Some(pixels) = counted(&stream)
            {
                largest = largest.max(pixels);
            }
        }
        Self { pdf, largest }
    }

    fn page(&self, index: usize) -> &Page<'_> {
        &self.pdf.pages()[index]
    }
}

/// Whether a stream is an image, which a page draws by name.
fn is_image(stream: &Stream<'_>) -> bool {
    stream
        .dict()
        .get::<Name<'_>>(b"Subtype")
        .is_some_and(|subtype| subtype.as_ref() == b"Image")
}

/// The pixels an image counts: its own, and those of its soft mask and its
/// stencil mask, which hayro decodes apart from it, each at its own size,
/// whatever the mask's stream gives as its `/Subtype`, or gives none. `None`
/// where any of the three is a codestream behind another filter, whose size
/// only decoding would find.
fn counted(stream: &Stream<'_>) -> Option<u64> {
    let dict = stream.dict();
    let mask = |key: &[u8]| {
        dict.get::<Stream<'_>>(key)
            .map_or(Some(0), |mask| decoded_pixels(&mask))
    };
    Some(
        decoded_pixels(stream)?
            .saturating_add(mask(b"SMask")?)
            .saturating_add(mask(b"Mask")?),
    )
}

/// The pixels hayro decodes an image or mask stream at, at least, or `None`
/// as [`codestream_pixels`] gives it.
fn decoded_pixels(stream: &Stream<'_>) -> Option<u64> {
    let dict = stream.dict();
    // hayro decodes an image at `/W` where its stream holds both that and
    // `/Width`, and at `/Width` otherwise. The larger of the two is at least
    // what it decodes, whichever key it reads first.
    let side = |short: &[u8], long: &[u8]| {
        dict.get::<u32>(short)
            .max(dict.get::<u32>(long))
            .map_or(0, u64::from)
    };
    let filters = stream.filters();
    let mut width = side(b"W", b"Width");
    // hayro's CCITT decoder fills a buffer `/Columns` wide and as high as the
    // image before it decodes a row, whatever width the image declares.
    if filters.contains(&Filter::CcittFaxDecode) {
        width = width.max(ccitt_columns(dict));
    }
    let codestream = codestream_pixels(stream, &filters)?;
    Some(width.saturating_mul(side(b"H", b"Height")).max(codestream))
}

/// The pixels of the size a JBIG2 or JPEG 2000 codestream gives, read by the
/// decoder hayro uses: the size hayro decodes a JBIG2 image at, and no less
/// than it decodes a JPEG 2000 image at, which it can only lower to suit the
/// size it draws. 0 for a stream with neither filter, or whose codestream
/// does not parse, which hayro decodes nothing from. `None` for a codestream behind another
/// filter, since only decoding the filters before it would find its size.
fn codestream_pixels(stream: &Stream<'_>, filters: &[Filter]) -> Option<u64> {
    let is_codestream = |filter: &Filter| matches!(filter, Filter::Jbig2Decode | Filter::JpxDecode);
    // hayro hands the first filter the stream's own bytes, decrypted, past a
    // leading `/Crypt`.
    let first = usize::from(filters.first() == Some(&Filter::Crypt));
    if filters.iter().skip(first + 1).any(is_codestream) {
        return None;
    }
    let size = match filters.get(first) {
        Some(Filter::Jbig2Decode) => {
            let data = stream.raw_data();
            hayro_jbig2::Page::new_embedded(&data, None, &hayro_jbig2::DecodeSettings::default())
                .ok()
                .map(|page| (page.width(), page.height()))
        }
        Some(Filter::JpxDecode) => {
            let data = stream.raw_data();
            // hayro's settings but its target resolution, which can only
            // lower the size hayro decodes at, so this reads the full size.
            // A bare codestream's size is read with
            // `from_codestream`, which refuses none that `new` reads, and a
            // JP2 file's with `new`.
            let settings = hayro_jpeg2000::DecodeSettings {
                resolve_palette_indices: false,
                strict: false,
                target_resolution: None,
                cancel: None,
            };
            hayro_jpeg2000::Image::from_codestream(&data, 1, &settings)
                .or_else(|_| hayro_jpeg2000::Image::new(&data, &settings))
                .ok()
                .map(|image| (image.width(), image.height()))
        }
        _ => None,
    };
    Some(size.map_or(0, |(width, height)| u64::from(width) * u64::from(height)))
}

/// The width hayro's CCITT decoder takes where the parameters give no
/// `/Columns`.
const CCITT_COLUMNS: u64 = 1728;

/// The widest `/Columns` any of a stream's decode parameters give, and at
/// least [`CCITT_COLUMNS`]: whichever parameters hayro pairs with the CCITT
/// filter, it decodes no wider.
fn ccitt_columns(dict: &Dict<'_>) -> u64 {
    let columns = |params: Dict<'_>| {
        params
            .get::<usize>(b"Columns")
            .map_or(CCITT_COLUMNS, |columns| {
                u64::try_from(columns).unwrap_or(u64::MAX)
            })
    };
    let mut widest = CCITT_COLUMNS;
    for key in [&b"DP"[..], b"DecodeParms"] {
        if let Some(params) = dict.get::<Dict<'_>>(key) {
            widest = widest.max(columns(params));
        }
        if let Some(array) = dict.get::<Array<'_>>(key) {
            for params in array.iter::<Object<'_>>().filter_map(Object::into_dict) {
                widest = widest.max(columns(params));
            }
        }
    }
    widest
}

impl Document for Open {
    fn page_count(&self) -> usize {
        self.pdf.pages().len()
    }

    fn page_box(&self, page: usize) -> (f64, f64) {
        let (width, height) = self.page(page).render_dimensions();
        (f64::from(width), f64::from(height))
    }

    fn measure(&self, page: usize) -> Measure {
        let page = self.page(page);
        let (width, height) = page.render_dimensions();
        // Device space in points, so an image's transform reads as points per
        // pixel.
        let mut context = Context::new(
            page.initial_transform(true).to_kurbo(),
            Rect::new(0.0, 0.0, f64::from(width), f64::from(height)),
            &InterpreterCache::new(),
            page.xref(),
            InterpreterSettings::default(),
        );
        let mut device = Measuring::new();
        hayro_interpret::interpret_page(page, &mut context, &mut device);
        // What the page draws through a tiling pattern, a soft mask or a
        // Type 3 glyph is counted one image at a time: the larger of the
        // file's largest image and the largest drawn there stands for it
        // where it alone passes the cap.
        let largest = self.largest.max(device.hidden_largest);
        if device.hidden && largest > PIXEL_CAP {
            device.measure.images.push(DrawnImage {
                pixels: largest,
                pixels_per_point: 0.0,
                area: 0.0,
            });
        }
        device.measure
    }

    fn declares_right_to_left(&self) -> bool {
        let xref = self.pdf.xref();
        xref.get::<Dict<'_>>(xref.root_id())
            .and_then(|catalog| catalog.get::<Dict<'_>>(VIEWER_PREFERENCES))
            .and_then(|preferences| preferences.get::<Name<'_>>(DIRECTION))
            .is_some_and(|direction| direction.as_ref() == b"R2L")
    }

    fn render(&self, page: usize, width: u32, height: u32) -> Result<Vec<u8>, String> {
        let page = self.page(page);
        let too_large = || format!("{width} x {height} pixels is too large to draw");
        let mut target = RenderContext::new(
            u16::try_from(width).map_err(|_| too_large())?,
            u16::try_from(height).map_err(|_| too_large())?,
        );
        let (box_width, box_height) = page.render_dimensions();
        // Scaled to exactly the size asked for, on both axes: hayro's own
        // `render` truncates each edge after scaling by one factor.
        let transform = Affine::scale_non_uniform(
            f64::from(width) / f64::from(box_width),
            f64::from(height) / f64::from(box_height),
        ) * page.initial_transform(true).to_kurbo();
        hayro::render_into(
            page,
            &hayro::RenderCache::default(),
            &InterpreterSettings::default(),
            &hayro::RenderSettings::default(),
            &mut target,
            transform,
        );
        target.flush();
        let mut pixmap = Pixmap::new(target.width(), target.height());
        target.render_with(
            &mut pixmap,
            &mut vello_cpu::Resources::default(),
            vello_cpu::RasterizerSettings {
                target_init: vello_cpu::TargetInit::Clear(WHITE),
                ..Default::default()
            },
        );
        // Laid on opaque white, so every pixel's alpha is full and its
        // premultiplied colour is its colour.
        Ok(pixmap
            .data_as_u8_slice()
            .as_chunks::<4>()
            .0
            .iter()
            .flat_map(|&[r, g, b, _]| [r, g, b])
            .collect())
    }
}

/// How deep hayro nests content: hayro-interpret's
/// `MAX_NESTED_INTERPRETATION_DEPTH`, which it does not export, in the release
/// [`VERSION`] names. Content that deep draws no form, tiling pattern or
/// Type 3 glyph, and content one level less deep no soft mask.
const NESTING_LIMIT: u32 = 50;

/// A device that records what a page draws and rasterises nothing.
struct Measuring {
    measure: Measure,
    /// The images already counted: one drawn again is decoded once.
    seen: HashSet<u128>,
    /// Whether the page draws through a tiling pattern, a soft mask or a
    /// Type 3 glyph, whose contents hayro draws apart from the page.
    hidden: bool,
    /// The most any one image drawn through those three counts, found by
    /// interpreting each with a device of its own.
    hidden_largest: u64,
    /// The tiling patterns and soft masks interpreted so far, by hayro's key:
    /// one drawn again draws the same images. The key holds no depth, which
    /// is why a page coming within reach of hayro's nesting limit is refused.
    interpreted: HashSet<u128>,
    /// How deep hayro nests the content this device is handed, at most: one
    /// past where the device that made it met it, or 0 for the page.
    nesting: u32,
    /// The clip paths pushed and not yet popped. hayro pushes one around each
    /// form's and each tiling pattern's content, so with `nesting` they bound
    /// how deep the content being drawn sits.
    clips: u32,
    /// The deepest that bound has reached here, nested devices included.
    deepest: u32,
}

impl Measuring {
    fn new() -> Self {
        Self {
            measure: Measure::default(),
            seen: HashSet::new(),
            hidden: false,
            hidden_largest: 0,
            interpreted: HashSet::new(),
            nesting: 0,
            clips: 0,
            deepest: 0,
        }
    }

    fn painted(&mut self, props: &DrawProps<'_>, mode: &DrawMode) {
        let visible = !matches!(mode, DrawMode::Invisible)
            && match &props.paint {
                Paint::Color(colour) => colour.to_rgba().to_rgba8()[3] > 0,
                Paint::Pattern(_) => true,
            };
        self.measure.paints |= visible;
        if let Some(mask) = &props.soft_mask {
            self.hide(Some(mask.cache_key()), |inner| mask.interpret(inner));
        }
        if let Paint::Pattern(pattern) = &props.paint
            && let Pattern::Tiling(tiling) = &**pattern
        {
            self.hide(Some(tiling.cache_key()), |inner| {
                tiling.interpret(inner, Affine::IDENTITY);
            });
        }
    }

    /// Notes that the page draws through a tiling pattern, a soft mask or a
    /// Type 3 glyph, and runs `interpret` on a device of its own, once for
    /// each `key`, or each time where there is none, for the largest image
    /// drawn there: an image drawn inline is in no stream the file lists, so
    /// only interpreting finds it. Once the page is too deep to measure,
    /// nothing more out of sight is interpreted: it is refused whatever that
    /// would draw.
    fn hide(&mut self, key: Option<u128>, interpret: impl FnOnce(&mut Self)) {
        self.hidden = true;
        if self.measure.too_deep || key.is_some_and(|key| !self.interpreted.insert(key)) {
            return;
        }
        let mut inner = Self::new();
        inner.nesting = self.nesting + self.clips + 1;
        inner.deepest = inner.nesting;
        inner.interpreted = std::mem::take(&mut self.interpreted);
        interpret(&mut inner);
        self.interpreted = inner.interpreted;
        // hayro's limit may have cut this content short here and not where it
        // is met again nearer the page, which the key skips: so the page is
        // refused rather than counted short.
        self.measure.too_deep |= inner.deepest + 1 >= NESTING_LIMIT;
        self.deepest = self.deepest.max(inner.deepest);
        let drawn = inner.measure.images.iter().map(|image| image.pixels);
        self.hidden_largest = drawn
            .chain([self.hidden_largest, inner.hidden_largest])
            .max()
            .unwrap_or(0);
    }
}

impl<'a> Device<'a> for Measuring {
    fn draw_path(&mut self, _: &BezPath, props: DrawProps<'a>, mode: &DrawMode) {
        self.painted(&props, mode);
    }

    fn draw_glyph_run(&mut self, run: &GlyphRun<'_, 'a>, props: DrawProps<'a>, mode: &DrawMode) {
        self.painted(&props, mode);
        for glyph in run.glyphs() {
            // A glyph whose stream and font name no resources draws with
            // those where it is shown. hayro's key leaves them out, and hayro
            // hands over no way to see them, so each showing is measured, as
            // hayro draws each.
            if let Glyph::Type3(type3) = &**glyph {
                self.hide(None, |inner| {
                    type3.interpret(inner, Affine::IDENTITY, Affine::IDENTITY, &props.paint);
                });
            }
        }
    }

    fn draw_image(&mut self, image: Image<'a, '_>, props: ImageDrawProps<'a>) {
        // hayro hands the image over with each pixel one step of its own
        // grid: the transform takes a step along each axis to its length on
        // the page, in points, and the grid's area to the image's.
        let [a, b, c, d, _, _] = props.transform.as_coeffs();
        let along_x = a.hypot(b);
        let along_y = c.hypot(d);
        let density = |step: f64| if step > 0.0 { 1.0 / step } else { 0.0 };
        let key = image.cache_key();
        // An image drawn twice is decoded once: its second draw adds no
        // pixels to the cap, though it still counts for the size rule. An
        // image drawn inline is counted from its own stream, as one drawn by
        // name is, and one whose size only decoding would find as over any
        // cap.
        let pixels = if self.seen.insert(key) {
            let stream = match &image {
                Image::Stencil(stencil) => stencil.stream(),
                Image::Raster(raster) => raster.stream(),
            };
            counted(stream).unwrap_or(u64::MAX)
        } else {
            0
        };
        self.measure.images.push(DrawnImage {
            pixels,
            pixels_per_point: density(along_x).max(density(along_y)),
            area: (a * d - b * c).abs() * (f64::from(image.width()) * f64::from(image.height())),
        });
    }

    fn push_clip_path(&mut self, _: &ClipPath) {
        self.clips += 1;
        self.deepest = self.deepest.max(self.nesting + self.clips);
    }

    fn push_transparency_group(
        &mut self,
        _: f32,
        mask: Option<SoftMask<'a>>,
        _: BlendMode,
        _: bool,
        _: bool,
    ) {
        // hayro hands over the soft mask an image or a transparency group is
        // drawn through here, and never with the image itself.
        if let Some(mask) = &mask {
            self.hide(Some(mask.cache_key()), |inner| mask.interpret(inner));
        }
    }

    fn pop_clip(&mut self) {
        self.clips = self.clips.saturating_sub(1);
    }

    fn pop_transparency_group(&mut self) {}
}
