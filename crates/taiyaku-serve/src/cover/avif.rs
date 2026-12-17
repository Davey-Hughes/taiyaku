//! AVIF decoding with pre-decode allocation bounds.
//!
//! The AVIF decoder reads the primary and alpha frames inside `libdav1d`
//! during construction, before `Limits` can be set. Inspect `ispe` dimensions
//! and every `av01` `OBU_SEQUENCE_HEADER` against `MAX_DECODE_ALLOC` first.

use std::borrow::Cow;
use std::collections::HashSet;
use std::io::Cursor;

use image::metadata::Orientation;
use image_avif::io::{DecodedImageAttributes, DecoderPreparedImage};
use image_avif::{ImageDecoder, ImageFormat, ImageReaderOptions, SpecCompliance};
use taiyaku_read::MAX_DECODE_ALLOC;

pub(super) fn decoder(page: &[u8]) -> Result<impl ImageDecoder + '_, String> {
    check_decode_bounds(page)?;
    let mut reader = ImageReaderOptions::with_format(Cursor::new(page), ImageFormat::Avif);
    reader.set_spec_compliance(SpecCompliance::Strict);
    reader.into_decoder().map_err(|e| e.to_string())
}

pub(super) fn dimensions(decoder: &mut impl ImageDecoder) -> Result<(u32, u32), String> {
    let prepared = decoder.prepare_image().map_err(|e| e.to_string())?;
    Ok(prepared.layout.dimensions())
}

// The pinned image version allocates a correctly aligned pixel buffer in
// `from_decoder`, but drops the attributes from its single pixel read.
struct WithOrientation<'a, D> {
    decoder: D,
    orientation: &'a mut Option<image_avif::metadata::Orientation>,
}

impl<D: ImageDecoder> ImageDecoder for WithOrientation<'_, D> {
    fn prepare_image(&mut self) -> image_avif::ImageResult<DecoderPreparedImage> {
        self.decoder.prepare_image()
    }

    fn read_image(&mut self, buf: &mut [u8]) -> image_avif::ImageResult<DecodedImageAttributes> {
        let attributes = self.decoder.read_image(buf)?;
        *self.orientation = attributes.orientation;
        Ok(attributes)
    }
}

pub(super) fn decode(
    mut decoder: impl ImageDecoder,
) -> Result<(image::DynamicImage, Orientation), String> {
    let prepared = decoder.prepare_image().map_err(|e| e.to_string())?;
    let mut limits = image_avif::Limits::default();
    limits.max_alloc = Some(MAX_DECODE_ALLOC);
    limits
        .reserve(prepared.total_bytes())
        .and_then(|()| decoder.set_limits(limits))
        .map_err(|e| e.to_string())?;

    // Move the existing pixel buffer across the two image versions.
    let mut orientation = None;
    let image = image_avif::DynamicImage::from_decoder(WithOrientation {
        decoder,
        orientation: &mut orientation,
    })
    .map_err(|e| e.to_string())?;
    let image = match image {
        image_avif::DynamicImage::ImageRgba8(pixels) => {
            let (width, height) = pixels.dimensions();
            image::ImageBuffer::from_raw(width, height, pixels.into_raw())
                .map(image::DynamicImage::ImageRgba8)
        }
        image_avif::DynamicImage::ImageRgba16(pixels) => {
            let (width, height) = pixels.dimensions();
            image::ImageBuffer::from_raw(width, height, pixels.into_raw())
                .map(image::DynamicImage::ImageRgba16)
        }
        _ => None,
    }
    .ok_or_else(|| "AVIF: unexpected decoded pixel layout".to_string())?;
    let orientation = orientation
        .and_then(|value| Orientation::from_exif(value.to_exif()))
        .unwrap_or(Orientation::NoTransforms);
    Ok((image, orientation))
}

struct BmffBox<'a> {
    kind: [u8; 4],
    payload: &'a [u8],
    payload_offset: usize,
}

struct BmffIter<'a> {
    slice: &'a [u8],
    base_offset: usize,
    pos: usize,
}

impl<'a> BmffIter<'a> {
    fn new(slice: &'a [u8], base_offset: usize) -> Self {
        Self {
            slice,
            base_offset,
            pos: 0,
        }
    }

    fn next_box(&mut self) -> Result<Option<BmffBox<'a>>, String> {
        if self.pos == self.slice.len() {
            return Ok(None);
        }
        let header = self
            .slice
            .get(self.pos..self.pos + 8)
            .ok_or("AVIF: truncated box header")?;
        let size32 = u32::from_be_bytes([header[0], header[1], header[2], header[3]]);
        let kind = [header[4], header[5], header[6], header[7]];
        let (mut header_len, total_size) = match size32 {
            1 => {
                let ext = self
                    .slice
                    .get(self.pos + 8..self.pos + 16)
                    .ok_or("AVIF: truncated extended box size")?;
                let size64 = u64::from_be_bytes(ext.try_into().map_err(|_| "AVIF: bad box size")?);
                let total = usize::try_from(size64).map_err(|_| "AVIF: box size overflows")?;
                if total < 16 {
                    return Err("AVIF: invalid extended box size".to_string());
                }
                (16usize, total)
            }
            0 => (8usize, self.slice.len() - self.pos),
            n => {
                let total = usize::try_from(n).map_err(|_| "AVIF: box size overflows")?;
                if total < 8 {
                    return Err("AVIF: invalid box size".to_string());
                }
                (8usize, total)
            }
        };
        if &kind == b"uuid" {
            header_len += 16;
            if total_size < header_len {
                return Err("AVIF: truncated uuid box header".to_string());
            }
        }
        let end = self
            .pos
            .checked_add(total_size)
            .ok_or("AVIF: box end overflows")?;
        let payload_start = self.pos + header_len;
        let payload = self
            .slice
            .get(payload_start..end)
            .ok_or("AVIF: truncated box payload")?;
        let payload_offset = self
            .base_offset
            .checked_add(payload_start)
            .ok_or("AVIF: box offset overflows")?;
        self.pos = end;
        Ok(Some(BmffBox {
            kind,
            payload,
            payload_offset,
        }))
    }
}

struct MdatSpan<'a> {
    file_offset: u64,
    payload: &'a [u8],
}

impl<'a> MdatSpan<'a> {
    fn get_extent(&self, offset: u64, len: u64) -> Option<&'a [u8]> {
        let rel = usize::try_from(offset.checked_sub(self.file_offset)?).ok()?;
        if len == 0 {
            self.payload.get(rel..)
        } else {
            let len = usize::try_from(len).ok()?;
            let end = rel.checked_add(len)?;
            self.payload.get(rel..end)
        }
    }
}

#[derive(Default)]
struct MetaInfo<'a> {
    pitm_id: Option<u32>,
    av01_ids: HashSet<u32>,
    auxl_refs: HashSet<(u32, u32)>,
    idat: Option<&'a [u8]>,
    iloc: Option<&'a [u8]>,
}

pub(super) fn check_decode_bounds(page: &[u8]) -> Result<(), String> {
    let mut mdat_spans = Vec::new();
    let mut meta = None;
    let mut has_movie = false;
    let mut iter = BmffIter::new(page, 0);
    let ftyp = iter
        .next_box()?
        .filter(|bx| &bx.kind == b"ftyp")
        .ok_or("AVIF: missing leading file type box")?;
    let sequence = matches!(ftyp.payload.get(..4), Some(b"avis" | b"msf1"))
        || ftyp.payload.get(8..).is_some_and(|brands| {
            brands
                .as_chunks::<4>()
                .0
                .iter()
                .any(|brand| matches!(brand, b"avis" | b"msf1"))
        });
    while let Some(bx) = iter.next_box()? {
        match &bx.kind {
            b"moov" => has_movie = true,
            b"mdat" => mdat_spans.push(MdatSpan {
                file_offset: u64::try_from(bx.payload_offset)
                    .map_err(|_| "AVIF: mdat offset overflows")?,
                payload: bx.payload,
            }),
            b"meta" => {
                if meta.is_some() {
                    return Err("AVIF: duplicate meta box".to_string());
                }
                meta = Some(parse_meta(bx.payload, bx.payload_offset)?);
            }
            _ => {}
        }
    }
    // An image sequence needs a movie box even when there is a primary still.
    if sequence && !has_movie {
        return Err("AVIF: image sequence is missing its movie box".to_string());
    }
    let meta = meta.ok_or("AVIF: missing meta box")?;
    let Some(iloc) = meta.iloc else {
        return Err("AVIF: missing iloc box".to_string());
    };
    check_iloc_items(page.len(), iloc, &meta, &mdat_spans)
}

fn parse_meta(payload: &[u8], payload_offset: usize) -> Result<MetaInfo<'_>, String> {
    let children = payload.get(4..).ok_or("AVIF: truncated meta box")?;
    if payload[0] != 0 {
        return Err("AVIF: unsupported meta version".to_string());
    }
    let mut info = MetaInfo::default();
    let mut iter = BmffIter::new(children, payload_offset + 4);
    while let Some(bx) = iter.next_box()? {
        match &bx.kind {
            b"iprp" => parse_iprp(bx.payload, bx.payload_offset)?,
            b"pitm" => info.pitm_id = Some(parse_pitm(bx.payload)?),
            b"iinf" => parse_iinf(bx.payload, bx.payload_offset, &mut info.av01_ids)?,
            b"iref" => parse_iref(bx.payload, bx.payload_offset, &mut info.auxl_refs)?,
            b"idat" => info.idat = Some(bx.payload),
            b"iloc" => info.iloc = Some(bx.payload),
            _ => {}
        }
    }
    Ok(info)
}

fn parse_iprp(payload: &[u8], payload_offset: usize) -> Result<(), String> {
    let mut iter = BmffIter::new(payload, payload_offset);
    while let Some(bx) = iter.next_box()? {
        if &bx.kind == b"ipco" {
            let mut ipco_iter = BmffIter::new(bx.payload, bx.payload_offset);
            while let Some(prop) = ipco_iter.next_box()? {
                match &prop.kind {
                    b"ispe" => parse_ispe(prop.payload)?,
                    b"av1C" if prop.payload.len() > 4 => {
                        let _ = scan_obu_stream(&prop.payload[4..])?;
                    }
                    _ => {}
                }
            }
        }
    }
    Ok(())
}

fn parse_ispe(payload: &[u8]) -> Result<(), String> {
    if payload.len() < 12 {
        return Err("AVIF: truncated ispe box".to_string());
    }
    let width = u32::from_be_bytes([payload[4], payload[5], payload[6], payload[7]]);
    let height = u32::from_be_bytes([payload[8], payload[9], payload[10], payload[11]]);
    check_min_dimensions(width, height)
}

fn parse_pitm(payload: &[u8]) -> Result<u32, String> {
    let version = *payload.first().ok_or("AVIF: truncated pitm box")?;
    match version {
        0 => {
            let bytes = payload.get(4..6).ok_or("AVIF: truncated pitm box")?;
            Ok(u32::from(u16::from_be_bytes([bytes[0], bytes[1]])))
        }
        1 => {
            let bytes = payload.get(4..8).ok_or("AVIF: truncated pitm box")?;
            Ok(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
        }
        _ => Err("AVIF: unsupported pitm version".to_string()),
    }
}

fn parse_iinf(
    payload: &[u8],
    payload_offset: usize,
    av01_ids: &mut HashSet<u32>,
) -> Result<(), String> {
    let version = *payload.first().ok_or("AVIF: truncated iinf box")?;
    let header_len = match version {
        0 => 6usize,
        1 => 8usize,
        _ => return Err("AVIF: unsupported iinf version".to_string()),
    };
    let children = payload
        .get(header_len..)
        .ok_or("AVIF: truncated iinf box")?;
    let mut iter = BmffIter::new(children, payload_offset + header_len);
    while let Some(bx) = iter.next_box()? {
        if &bx.kind != b"infe" {
            return Err("AVIF: unexpected box in iinf".to_string());
        }
        let infe_ver = *bx.payload.first().ok_or("AVIF: truncated infe box")?;
        let parsed = match infe_ver {
            2 if bx.payload.len() >= 12 => Some((
                u32::from(u16::from_be_bytes([bx.payload[4], bx.payload[5]])),
                [bx.payload[8], bx.payload[9], bx.payload[10], bx.payload[11]],
            )),
            3 if bx.payload.len() >= 14 => Some((
                u32::from_be_bytes([bx.payload[4], bx.payload[5], bx.payload[6], bx.payload[7]]),
                [
                    bx.payload[10],
                    bx.payload[11],
                    bx.payload[12],
                    bx.payload[13],
                ],
            )),
            _ => None,
        };
        if let Some((id, item_type)) = parsed
            && &item_type == b"av01"
        {
            av01_ids.insert(id);
        }
    }
    Ok(())
}

fn parse_iref(
    payload: &[u8],
    payload_offset: usize,
    auxl_refs: &mut HashSet<(u32, u32)>,
) -> Result<(), String> {
    let version = *payload.first().ok_or("AVIF: truncated iref box")?;
    if version > 1 {
        return Err("AVIF: unsupported iref version".to_string());
    }
    let id_len = if version == 0 { 2usize } else { 4usize };
    let children = payload.get(4..).ok_or("AVIF: truncated iref box")?;
    let mut iter = BmffIter::new(children, payload_offset + 4);
    while let Some(bx) = iter.next_box()? {
        if &bx.kind != b"auxl" {
            continue;
        }
        let mut cursor = ByteCursor::new(bx.payload);
        let from_id = read_item_id(&mut cursor, id_len)?;
        let ref_count = cursor.read_u16()?;
        for _ in 0..ref_count {
            let to_id = read_item_id(&mut cursor, id_len)?;
            auxl_refs.insert((from_id, to_id));
        }
    }
    Ok(())
}

fn read_item_id(cursor: &mut ByteCursor<'_>, id_len: usize) -> Result<u32, String> {
    match id_len {
        2 => cursor.read_u16().map(u32::from),
        4 => cursor.read_u32(),
        _ => unreachable!(),
    }
}

const WORK_BUDGET_ERROR: &str = "AVIF: item data exceeds container work budget";

struct ExtentBudget {
    remaining: usize,
    max_item_bytes: usize,
    mdat_lookup_cost: usize,
}

impl ExtentBudget {
    fn new(page_len: usize, mdat_count: usize) -> Result<Self, String> {
        Ok(Self {
            // Extents can alias the same data, and zero-width fields can
            // describe extents without taking up any bytes in the file.
            remaining: page_len.checked_mul(8).ok_or(WORK_BUDGET_ERROR)?,
            max_item_bytes: page_len.checked_mul(2).ok_or(WORK_BUDGET_ERROR)?.max(1024),
            mdat_lookup_cost: (usize::BITS - mdat_count.leading_zeros()) as usize + 1,
        })
    }

    fn charge(&mut self, cost: usize) -> Result<(), String> {
        self.remaining = self.remaining.checked_sub(cost).ok_or(WORK_BUDGET_ERROR)?;
        Ok(())
    }
}

fn check_iloc_items(
    page_len: usize,
    iloc: &[u8],
    meta: &MetaInfo<'_>,
    mdat_spans: &[MdatSpan<'_>],
) -> Result<(), String> {
    let mut cursor = ByteCursor::new(iloc);
    let version = cursor.read_u8()?;
    if version > 2 {
        return Err("AVIF: unsupported iloc version".to_string());
    }
    cursor.skip(3)?; // flags
    let sizes1 = cursor.read_u8()?;
    let sizes2 = cursor.read_u8()?;
    let offset_len = iloc_field_len(sizes1 >> 4)?;
    let length_len = iloc_field_len(sizes1 & 0x0f)?;
    let base_offset_len = iloc_field_len(sizes2 >> 4)?;
    let index_len = if version >= 1 {
        iloc_field_len(sizes2 & 0x0f)?
    } else {
        0
    };
    let item_count = if version < 2 {
        u32::from(cursor.read_u16()?)
    } else {
        cursor.read_u32()?
    };

    let mut primary_usage: Option<ItemAlloc> = None;
    let mut alpha_planar = 0u128;
    let mut budget = ExtentBudget::new(page_len, mdat_spans.len())?;

    for _ in 0..item_count {
        let item_id = if version < 2 {
            u32::from(cursor.read_u16()?)
        } else {
            cursor.read_u32()?
        };
        let construction_method = if version == 0 {
            0
        } else {
            cursor.read_u16()? & 0x0f
        };
        let data_ref_idx = cursor.read_u16()?;
        let base_offset = cursor.read_uint_be(base_offset_len)?;
        let extent_count = cursor.read_u16()?;
        if extent_count == 0 {
            return Err("AVIF: empty iloc extent list".to_string());
        }

        if !meta.av01_ids.contains(&item_id) {
            let entry_len = index_len + offset_len + length_len;
            cursor.skip(usize::from(extent_count) * entry_len)?;
            continue;
        }
        if data_ref_idx != 0 || construction_method > 1 {
            return Err("AVIF: unsupported av01 item storage".to_string());
        }

        let coded = resolve_item_data(
            &mut cursor,
            &mut budget,
            construction_method,
            base_offset,
            extent_count,
            (index_len, offset_len, length_len),
            meta.idat,
            mdat_spans,
        )?;
        let usage = scan_obu_stream(&coded)?;
        let is_primary = meta.pitm_id == Some(item_id);
        let is_alpha = meta
            .pitm_id
            .is_some_and(|primary| meta.auxl_refs.contains(&(item_id, primary)));
        if (is_primary || is_alpha) && usage.max_planar_bytes == 0 {
            return Err("AVIF: av01 item missing sequence header".to_string());
        }
        if is_primary {
            primary_usage = Some(usage);
        } else if is_alpha {
            alpha_planar = alpha_planar.max(usage.max_planar_bytes);
        }
    }

    let primary = primary_usage.ok_or("AVIF: missing av01 primary item")?;
    let total = primary
        .max_output_bytes
        .saturating_add(primary.max_planar_bytes)
        .saturating_add(alpha_planar);
    if total > u128::from(MAX_DECODE_ALLOC) {
        return Err(format!(
            "AVIF decoded image and alpha exceed memory limit ({total} > {MAX_DECODE_ALLOC} bytes)"
        ));
    }
    Ok(())
}

#[expect(clippy::too_many_arguments)]
fn resolve_item_data<'a>(
    cursor: &mut ByteCursor<'_>,
    budget: &mut ExtentBudget,
    construction_method: u16,
    base_offset: u64,
    extent_count: u16,
    field_lens: (usize, usize, usize),
    idat: Option<&'a [u8]>,
    mdat_spans: &[MdatSpan<'a>],
) -> Result<Cow<'a, [u8]>, String> {
    let (index_len, offset_len, length_len) = field_lens;
    let mut assembled = Vec::new();

    for _ in 0..extent_count {
        budget.charge(if construction_method == 1 {
            1
        } else {
            budget.mdat_lookup_cost
        })?;
        cursor.skip(index_len)?;
        let rel_offset = cursor.read_uint_be(offset_len)?;
        let extent_len = cursor.read_uint_be(length_len)?;
        let offset = base_offset
            .checked_add(rel_offset)
            .ok_or("AVIF: iloc offset overflows")?;
        let slice = lookup_extent(construction_method, offset, extent_len, idat, mdat_spans)?;
        if extent_count == 1 {
            budget.charge(slice.len())?;
            return Ok(Cow::Borrowed(slice));
        }
        if assembled
            .len()
            .checked_add(slice.len())
            .is_none_or(|len| len > budget.max_item_bytes)
        {
            return Err("AVIF: iloc extents exceed container size".to_string());
        }
        // Charge both the copy and the later inspection before copying.
        budget.charge(slice.len().checked_mul(2).ok_or(WORK_BUDGET_ERROR)?)?;
        assembled.extend_from_slice(slice);
    }

    Ok(Cow::Owned(assembled))
}

fn lookup_extent<'a>(
    construction_method: u16,
    offset: u64,
    extent_len: u64,
    idat: Option<&'a [u8]>,
    mdat_spans: &[MdatSpan<'a>],
) -> Result<&'a [u8], String> {
    if construction_method == 1 {
        let idat = idat.ok_or("AVIF: missing idat box for iloc item")?;
        let start = usize::try_from(offset).map_err(|_| "AVIF: idat offset overflows")?;
        if extent_len == 0 {
            return idat
                .get(start..)
                .ok_or_else(|| "AVIF: idat extent out of bounds".to_string());
        }
        let len = usize::try_from(extent_len).map_err(|_| "AVIF: idat length overflows")?;
        let end = start.checked_add(len).ok_or("AVIF: idat end overflows")?;
        return idat
            .get(start..end)
            .ok_or_else(|| "AVIF: idat extent out of bounds".to_string());
    }
    // Top-level boxes are disjoint and collected in file order.
    let after = mdat_spans.partition_point(|span| span.file_offset <= offset);
    after
        .checked_sub(1)
        .and_then(|index| mdat_spans.get(index))
        .and_then(|span| span.get_extent(offset, extent_len))
        .ok_or_else(|| "AVIF: mdat extent out of bounds".to_string())
}

fn iloc_field_len(nibble: u8) -> Result<usize, String> {
    match nibble {
        0 => Ok(0),
        4 => Ok(4),
        8 => Ok(8),
        _ => Err("AVIF: invalid iloc field size".to_string()),
    }
}

#[derive(Default, Clone, Copy)]
struct ItemAlloc {
    max_output_bytes: u128,
    max_planar_bytes: u128,
}

fn scan_obu_stream(coded: &[u8]) -> Result<ItemAlloc, String> {
    let mut pos = 0usize;
    let mut alloc = ItemAlloc::default();
    while pos < coded.len() {
        let hdr = coded[pos];
        if hdr & 0x80 != 0 {
            return Err("AVIF: invalid AV1 OBU forbidden bit".to_string());
        }
        let obu_type = (hdr >> 3) & 0x0f;
        let has_extension = hdr & 0x04 != 0;
        let has_size = hdr & 0x02 != 0;
        pos += 1;
        if has_extension {
            if pos >= coded.len() {
                return Err("AVIF: truncated AV1 OBU extension header".to_string());
            }
            pos += 1;
        }
        let payload = if has_size {
            let obu_size = read_uleb128(coded, &mut pos)?;
            let end = pos
                .checked_add(obu_size)
                .ok_or("AVIF: AV1 OBU size overflows")?;
            let slice = coded.get(pos..end).ok_or("AVIF: truncated AV1 OBU")?;
            pos = end;
            slice
        } else {
            let slice = &coded[pos..];
            pos = coded.len();
            slice
        };
        if obu_type == 1 {
            let seq = parse_sequence_header_obu(payload)?;
            check_seq_alloc(seq)?;
            alloc.max_output_bytes = alloc.max_output_bytes.max(seq.output_bytes);
            alloc.max_planar_bytes = alloc.max_planar_bytes.max(seq.planar_bytes);
        }
    }
    Ok(alloc)
}

fn read_uleb128(bytes: &[u8], pos: &mut usize) -> Result<usize, String> {
    let mut value = 0u64;
    for shift in (0..56).step_by(7) {
        let byte = *bytes.get(*pos).ok_or("AVIF: truncated AV1 OBU size")?;
        *pos += 1;
        value |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return usize::try_from(value).map_err(|_| "AVIF: AV1 OBU size overflows".to_string());
        }
    }
    Err("AVIF: invalid AV1 OBU leb128 size".to_string())
}

#[derive(Clone, Copy)]
struct SeqAlloc {
    width: u32,
    height: u32,
    output_bytes: u128,
    planar_bytes: u128,
}

fn parse_sequence_header_obu(payload: &[u8]) -> Result<SeqAlloc, String> {
    let mut br = BitReader::new(payload);
    let seq_profile = br.read_bits(3)?;
    if seq_profile > 2 {
        return Err("AVIF: unsupported AV1 sequence profile".to_string());
    }
    let _still_picture = br.read_bit()?;
    let reduced_still = br.read_bit()?;
    if reduced_still {
        br.skip_bits(5)?; // seq_level_idx[0]
    } else {
        let timing_info_present = br.read_bit()?;
        let mut decoder_model_info_present = false;
        let mut buffer_delay_len_minus_1 = 0u32;
        if timing_info_present {
            br.skip_bits(64)?; // num_units_in_display_tick + time_scale
            if br.read_bit()? {
                let _ = br.read_uvlc()?;
            }
            decoder_model_info_present = br.read_bit()?;
            if decoder_model_info_present {
                buffer_delay_len_minus_1 = br.read_bits(5)?;
                br.skip_bits(42)?; // decoding_tick(32) + removal_time_len(5) + pres_time_len(5)
            }
        }
        let initial_display_delay_present = br.read_bit()?;
        let operating_points_minus_1 = br.read_bits(5)?;
        for _ in 0..=operating_points_minus_1 {
            br.skip_bits(12)?; // operating_point_idc
            let seq_level_idx = br.read_bits(5)?;
            if seq_level_idx > 7 {
                br.skip_bits(1)?;
            }
            if decoder_model_info_present && br.read_bit()? {
                let delay_bits = usize::try_from(buffer_delay_len_minus_1 + 1)
                    .map_err(|_| "AVIF: invalid buffer delay length".to_string())?;
                br.skip_bits(delay_bits * 2 + 1)?;
            }
            if initial_display_delay_present && br.read_bit()? {
                br.skip_bits(4)?;
            }
        }
    }

    let width_bits = u8::try_from(br.read_bits(4)? + 1).expect("4-bit width + 1 <= 16");
    let height_bits = u8::try_from(br.read_bits(4)? + 1).expect("4-bit height + 1 <= 16");
    let width = br.read_bits(width_bits)? + 1;
    let height = br.read_bits(height_bits)? + 1;

    if !reduced_still && br.read_bit()? {
        // frame_id_numbers_present_flag
        br.skip_bits(7)?;
    }
    br.skip_bits(3)?; // use_128x128_superblock, enable_filter_intra, enable_intra_edge_filter
    if !reduced_still {
        br.skip_bits(4)?; // interintra, masked, warped, dual_filter
        let enable_order_hint = br.read_bit()?;
        if enable_order_hint {
            br.skip_bits(2)?;
        }
        let seq_force_screen_content_tools = if br.read_bit()? { 2 } else { br.read_bits(1)? };
        if seq_force_screen_content_tools > 0 && !br.read_bit()? {
            br.skip_bits(1)?;
        }
        if enable_order_hint {
            br.skip_bits(3)?;
        }
    }
    br.skip_bits(3)?; // enable_superres, enable_cdef, enable_restoration

    let high_bitdepth = br.read_bit()?;
    let twelve_bit = seq_profile == 2 && high_bitdepth && br.read_bit()?;
    let mono_chrome = seq_profile != 1 && br.read_bit()?;
    let (cp, tc, mc) = if br.read_bit()? {
        (br.read_bits(8)?, br.read_bits(8)?, br.read_bits(8)?)
    } else {
        (2, 2, 2)
    };
    let bpc_bytes: u128 = if high_bitdepth { 2 } else { 1 };
    let planar_half_bytes = if mono_chrome {
        2 * bpc_bytes
    } else if cp == 1 && tc == 13 && mc == 0 {
        6 * bpc_bytes
    } else {
        br.skip_bits(1)?; // color_range
        match seq_profile {
            0 => 3 * bpc_bytes,
            1 => 6 * bpc_bytes,
            _ if high_bitdepth && twelve_bit => {
                if br.read_bit()? {
                    if br.read_bit()? {
                        3 * bpc_bytes
                    } else {
                        4 * bpc_bytes
                    }
                } else {
                    6 * bpc_bytes
                }
            }
            _ => 4 * bpc_bytes,
        }
    };

    let pixels = u128::from(width) * u128::from(height);
    let output_bytes = pixels * if high_bitdepth { 8 } else { 4 };
    let planar_bytes = (pixels * planar_half_bytes).div_ceil(2);
    Ok(SeqAlloc {
        width,
        height,
        output_bytes,
        planar_bytes,
    })
}

fn check_min_dimensions(width: u32, height: u32) -> Result<(), String> {
    if width == 0 || height == 0 {
        return Err("AVIF: zero dimensions".to_string());
    }
    let min_bytes = u128::from(width) * u128::from(height) * 4;
    if min_bytes > u128::from(MAX_DECODE_ALLOC) {
        return Err(format!(
            "AVIF dimensions {width}x{height} exceed memory limit ({min_bytes} > {MAX_DECODE_ALLOC} bytes)"
        ));
    }
    Ok(())
}

fn check_seq_alloc(seq: SeqAlloc) -> Result<(), String> {
    check_min_dimensions(seq.width, seq.height)?;
    let total = seq.output_bytes.saturating_add(seq.planar_bytes);
    if total > u128::from(MAX_DECODE_ALLOC) {
        return Err(format!(
            "AVIF frame {}x{} exceeds memory limit ({total} > {MAX_DECODE_ALLOC} bytes)",
            seq.width, seq.height
        ));
    }
    Ok(())
}

struct ByteCursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> ByteCursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn take(&mut self, len: usize) -> Result<&'a [u8], String> {
        let end = self.pos.checked_add(len).ok_or("AVIF: offset overflows")?;
        let slice = self
            .bytes
            .get(self.pos..end)
            .ok_or("AVIF: truncated iloc/iref data")?;
        self.pos = end;
        Ok(slice)
    }

    fn skip(&mut self, len: usize) -> Result<(), String> {
        let _ = self.take(len)?;
        Ok(())
    }

    fn read_u8(&mut self) -> Result<u8, String> {
        Ok(self.take(1)?[0])
    }

    fn read_u16(&mut self) -> Result<u16, String> {
        let b = self.take(2)?;
        Ok(u16::from_be_bytes([b[0], b[1]]))
    }

    fn read_u32(&mut self) -> Result<u32, String> {
        let b = self.take(4)?;
        Ok(u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn read_uint_be(&mut self, len: usize) -> Result<u64, String> {
        match len {
            0 => Ok(0),
            4 => self.read_u32().map(u64::from),
            8 => {
                let b = self.take(8)?;
                Ok(u64::from_be_bytes([
                    b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                ]))
            }
            _ => Err("AVIF: invalid integer width".to_string()),
        }
    }
}

struct BitReader<'a> {
    bytes: &'a [u8],
    byte_idx: usize,
    bit_offset: u8,
}

impl<'a> BitReader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            byte_idx: 0,
            bit_offset: 0,
        }
    }

    fn read_bit(&mut self) -> Result<bool, String> {
        let byte = *self
            .bytes
            .get(self.byte_idx)
            .ok_or("AVIF: truncated AV1 sequence header")?;
        let bit = (byte >> (7 - self.bit_offset)) & 1 != 0;
        self.bit_offset += 1;
        if self.bit_offset == 8 {
            self.byte_idx += 1;
            self.bit_offset = 0;
        }
        Ok(bit)
    }

    fn read_bits(&mut self, count: u8) -> Result<u32, String> {
        let mut out = 0u32;
        for _ in 0..count {
            out = (out << 1) | u32::from(self.read_bit()?);
        }
        Ok(out)
    }

    fn skip_bits(&mut self, count: usize) -> Result<(), String> {
        let new_bit = usize::from(self.bit_offset)
            .checked_add(count)
            .ok_or("AVIF: AV1 header skip overflows")?;
        let end_byte = self
            .byte_idx
            .checked_add(new_bit / 8)
            .ok_or("AVIF: AV1 header skip overflows")?;
        let end_bit = u8::try_from(new_bit % 8).expect("mod 8 < 8");
        if end_byte > self.bytes.len() || (end_byte == self.bytes.len() && end_bit > 0) {
            return Err("AVIF: truncated AV1 sequence header".to_string());
        }
        self.byte_idx = end_byte;
        self.bit_offset = end_bit;
        Ok(())
    }

    fn read_uvlc(&mut self) -> Result<u32, String> {
        let mut leading_zeros = 0u32;
        while !self.read_bit()? {
            leading_zeros += 1;
        }
        if leading_zeros >= 32 {
            return Ok(u32::MAX);
        }
        let bits = u8::try_from(leading_zeros).expect("< 32");
        let value = self.read_bits(bits)?;
        Ok(value + (1u32 << leading_zeros) - 1)
    }
}
