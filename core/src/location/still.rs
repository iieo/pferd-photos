//! JPEG with everything that is attached to it, PNG, GIF and WebP.

use memchr::memchr;

use super::{Parsed, Plan, Span, Stop, movie};

const EXIF: &[u8] = b"Exif\0\0";
const XMP: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";
const MORE_XMP: &[u8] = b"http://ns.adobe.com/xmp/extension/\0";
const MPF: &[u8] = b"MPF\0";
const GAIN_MAP: &[u8] = b"urn:iso:std:iso:ts:21496:-1\0";
/// GUID, length of the whole packet and offset of this piece.
const MORE_XMP_HEADER: u64 = 32 + 4 + 4;

/// An extended XMP packet that is spread over several segments.
#[derive(Default)]
struct MoreXmp {
    /// Offset in the packet and place in the file, after the header of the segment.
    pieces: Vec<(u32, Span)>,
    segments: Vec<Span>,
    length: Option<u32>,
}

impl Plan<'_> {
    pub(super) fn jpeg_with_trailer(&mut self, whole: Span) -> Parsed<()> {
        let mut attached = Vec::new();
        let mut at = self.jpeg_with(whole, 0, &mut attached)?;
        // Other pictures and the video of a motion photo follow behind the end.
        while at < whole.end {
            let rest = Span::new(at, whole.end);
            let mark = self.mark();
            let head = self.read(at, rest.len().min(12))?;
            let found = match head.as_slice() {
                [0xFF, 0xD8, 0xFF, ..] => self.jpeg(rest, 1),
                [_, _, _, _, kind @ ..] if movie::is_start(kind) => self.boxes(rest, 1),
                _ => Err(Stop::Unknown),
            };
            at = match found {
                Ok(end) if end > at => end,
                Err(Stop::Io(error)) => return Err(Stop::Io(error)),
                _ => {
                    self.undo(mark);
                    let next = attached.iter().copied().filter(|next| *next > at).min();
                    let next = next.unwrap_or(whole.end).min(whole.end);
                    self.hide(Span::new(at, next))?;
                    next
                }
            };
        }
        Ok(())
    }

    /// Returns where the picture ends.
    pub(super) fn jpeg(&mut self, whole: Span, depth: u32) -> Parsed<u64> {
        self.jpeg_with(whole, depth, &mut Vec::new())
    }

    fn jpeg_with(&mut self, whole: Span, depth: u32, attached: &mut Vec<u64>) -> Parsed<u64> {
        if depth > super::MAX_DEPTH || self.array(whole.start)? != [0xFF, 0xD8] {
            return Err(Stop::Unknown);
        }
        let mut more_xmp = MoreXmp::default();
        let mut packets = Vec::new();
        let mut at = whole.start + 2;
        loop {
            let [marker, mut code] = self.array(at)?;
            if marker != 0xFF {
                return Err(Stop::Unknown);
            }
            while code == 0xFF {
                at += 1;
                [code] = self.array(at + 1)?;
            }
            at += 2;
            match code {
                0xD9 => break,
                0xD0..=0xD7 | 0x01 => continue,
                0xC0..=0xCF | 0xDA..=0xDF | 0xE0..=0xEF | 0xFE => {}
                _ => return Err(Stop::Unknown),
            }
            let length = u64::from(u16::from_be_bytes(self.array(at)?));
            let segment = Span::new(at + 2, at + length);
            if length < 2 || segment.end > whole.end {
                return Err(Stop::Unknown);
            }
            match code {
                0xE0..=0xEF => {
                    self.application(code, segment, depth, &mut more_xmp, &mut packets, attached)?;
                }
                0xFE => {
                    // Programs would show a hidden comment as gibberish.
                    self.patch(at - 1, vec![0xEF])?;
                    self.hide(segment)?;
                }
                _ => {}
            }
            at = segment.end;
            if code == 0xDA {
                at = self.next_marker(at, whole.end)?;
            }
        }
        // The packets name a digest of the extended one, so they may only do that if it is
        // still the same.
        let is_same = self.extended_xmp(&more_xmp)?;
        for packet in packets {
            let text = Span::new(packet + XMP.len() as u64, self.segment_end(packet)?);
            if !self.xmp_parts(&[text], is_same)? {
                self.hide(Span::new(packet, text.end))?;
            }
        }
        Ok(at)
    }

    fn segment_end(&mut self, segment: u64) -> Parsed<u64> {
        let length = u64::from(u16::from_be_bytes(self.array(segment - 2)?));
        Ok(segment - 2 + length)
    }

    fn application(
        &mut self,
        code: u8,
        segment: Span,
        depth: u32,
        more_xmp: &mut MoreXmp,
        packets: &mut Vec<u64>,
        attached: &mut Vec<u64>,
    ) -> Parsed<()> {
        let head = self.read(segment.start, segment.len().min(64))?;
        let after = |name: &[u8]| Span::new(segment.start + name.len() as u64, segment.end);
        match code {
            0xE0 if head.starts_with(b"JFIF\0") && segment.len() <= 14 => Ok(()),
            // Apple announces a list of attached pictures there.
            0xE0 if head.get(14..) == Some(b"AMPF") && head.starts_with(b"JFIF\0") => Ok(()),
            // With a small picture of its own behind the header.
            0xE0 if head.starts_with(b"JFIF\0") => {
                self.patch(segment.start + 12, vec![0, 0])?;
                self.hide(Span::new(segment.start + 14, segment.end))
            }
            0xE1 if head.starts_with(EXIF) => self.exif(after(EXIF), depth + 1),
            0xE1 if head.starts_with(XMP) => {
                packets.push(segment.start);
                Ok(())
            }
            0xE1 if head.starts_with(MORE_XMP) => {
                let header = after(MORE_XMP);
                more_xmp.segments.push(segment);
                if header.len() > MORE_XMP_HEADER {
                    let length = u32::from_be_bytes(self.array(header.start + 32)?);
                    let offset = u32::from_be_bytes(self.array(header.start + 36)?);
                    let piece = Span::new(header.start + MORE_XMP_HEADER, header.end);
                    let is_known = more_xmp.length.is_none_or(|known| known == length);
                    more_xmp.length = Some(if is_known { length } else { 0 });
                    more_xmp.pieces.push((offset, piece));
                }
                Ok(())
            }
            0xE2 if head.starts_with(b"ICC_PROFILE\0") || head.starts_with(GAIN_MAP) => Ok(()),
            0xE2 if head.starts_with(MPF) => {
                self.other_pictures(after(MPF), attached)?;
                Ok(())
            }
            // Without it the colours are wrong.
            0xEE if head.starts_with(b"Adobe") && segment.len() <= 12 => Ok(()),
            _ => self.hide(segment),
        }
    }

    /// The list of attached pictures. A maker note cannot be in it, so it stays as it is if
    /// it has the usual form.
    fn other_pictures(&mut self, list: Span, attached: &mut Vec<u64>) -> Parsed<()> {
        let bytes = self.read(list.start, list.len())?;
        let is_little = bytes.starts_with(b"II");
        let number = |at: usize, size: usize| {
            let bytes = bytes.get(at..at.checked_add(size)?)?;
            let add = |sum: usize, byte: &u8| sum << 8 | usize::from(*byte);
            Some(if is_little {
                bytes.iter().rev().fold(0, add)
            } else {
                bytes.iter().fold(0, add)
            })
        };
        let known = (|| {
            let first = number(4, 4)?;
            let count = number(first, 2)?;
            let mut used = first + 2 + count.checked_mul(12)? + 4;
            let mut pictures = Vec::new();
            for n in 0..count {
                let entry = first + 2 + n * 12;
                match number(entry, 2)? {
                    // Version, number of pictures, their unique names, number of frames.
                    0xB000 | 0xB001 | 0xB004 => {}
                    0xB002 => {
                        let (length, at) = (number(entry + 4, 4)?, number(entry + 8, 4)?);
                        used = used.max(at.checked_add(length)?);
                        for picture in 0..(length / 16).min(100) {
                            pictures.push(number(at + picture * 16 + 8, 4)? as u64);
                        }
                    }
                    _ => return None,
                }
            }
            (used <= bytes.len()).then_some((used, pictures))
        })();
        let Some((used, pictures)) = known else {
            return self.hide(Span::new(list.start - MPF.len() as u64, list.end));
        };
        attached.extend(pictures.into_iter().map(|offset| list.start + offset));
        self.hide(Span::new(list.start + used as u64, list.end))
    }

    /// Whether it stays exactly as it is.
    fn extended_xmp(&mut self, more: &MoreXmp) -> Parsed<bool> {
        let mut pieces = more.pieces.clone();
        pieces.sort_unstable();
        let mut length = 0;
        let is_complete = pieces.iter().all(|(offset, piece)| {
            let fits = u64::from(*offset) == length;
            length += piece.len();
            fits
        }) && more.length.map(u64::from) == Some(length)
            && more.pieces.len() == more.segments.len();
        if is_complete {
            let mark = self.mark();
            let spans: Vec<Span> = pieces.iter().map(|(_, piece)| *piece).collect();
            let before = self.patches.len();
            if self.xmp_parts(&spans, false)? && self.patches.len() == before {
                return Ok(true);
            }
            self.undo(mark);
        }
        for segment in &more.segments {
            self.hide(*segment)?;
        }
        Ok(false)
    }

    /// The first marker after compressed data.
    fn next_marker(&mut self, mut at: u64, end: u64) -> Parsed<u64> {
        const STEP: u64 = 1 << 16;
        // Every picture in a file can end in the middle of a block.
        let limit = self.source.len().saturating_mul(4).saturating_add(1 << 20);
        loop {
            // This is the only place where whole files are read. Pictures in one file may
            // overlap, so it has a limit of its own.
            if self.scanned > limit {
                return Err(Stop::Unknown);
            }
            let is_known =
                |start: u64, block: &[u8]| start <= at && at + 2 <= start + block.len() as u64;
            let is_reused = is_known(self.block.0, &self.block.1);
            if !is_reused {
                let block = self.read(at, STEP.min(end.saturating_sub(at)))?;
                if block.len() < 2 {
                    return Err(Stop::Unknown);
                }
                self.read = self.read.saturating_sub(block.len() as u64);
                self.scanned += block.len() as u64;
                self.block = (at, block);
            }
            let (start, block) = (self.block.0, &self.block.1);
            let skipped = usize::try_from(at - start).map_err(|_| Stop::Unknown)?;
            // The block can go on behind the end of this picture.
            let block = block.get(skipped..).unwrap_or_default();
            let left = usize::try_from(end.saturating_sub(at)).unwrap_or(usize::MAX);
            let block = block.get(..left.min(block.len())).unwrap_or_default();
            if block.len() < 2 {
                return Err(Stop::Unknown);
            }
            let mut from = 0;
            while let Some(found) = block.get(from..).and_then(|rest| memchr(0xFF, rest)) {
                let marker = from + found;
                match block.get(marker + 1) {
                    Some(0 | 0xD0..=0xD7) => from = marker + 2,
                    Some(0xFF) => from = marker + 1,
                    Some(_) => {
                        self.scanned += if is_reused { marker as u64 } else { 0 };
                        return Ok(at + marker as u64);
                    }
                    None => break,
                }
            }
            self.scanned += if is_reused { block.len() as u64 } else { 0 };
            at += block.len() as u64 - 1;
        }
    }

    pub(super) fn png(&mut self, whole: Span) -> Parsed<()> {
        const KEEP: [&[u8; 4]; 23] = [
            b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"gAMA", b"cHRM", b"sRGB", b"iCCP",
            b"sBIT", b"bKGD", b"hIST", b"pHYs", b"sPLT", b"tIME", b"cICP", b"mDCV", b"cLLI",
            b"acTL", b"fcTL", b"fdAT", b"oFFs", b"CgBI",
        ];
        const TEXT: &[u8] = b"XML:com.adobe.xmp\0\0\0\0\0";
        let mut at = whole.start + 8;
        loop {
            let [a, b, c, d, kind @ ..] = self.array::<8>(at)?;
            let length = u64::from(u32::from_be_bytes([a, b, c, d]));
            let data = Span::new(at + 8, at + 8 + length);
            if data.end + 4 > whole.end || !kind.iter().all(u8::is_ascii_alphabetic) {
                return Err(Stop::Unknown);
            }
            if KEEP.contains(&&kind) {
                at = data.end + 4;
                if &kind == b"IEND" {
                    break;
                }
                continue;
            }
            // Capital letter: the picture cannot be shown without it.
            if kind.first().is_some_and(u8::is_ascii_uppercase) {
                return Err(Stop::Unknown);
            }
            let is_xmp = &kind == b"iTXt"
                && length > TEXT.len() as u64
                && self.read(data.start, TEXT.len() as u64)? == TEXT;
            let packet = Span::new(data.start + TEXT.len() as u64, data.end);
            if &kind == b"eXIf" {
                self.exif(data, 1)?;
            } else if !is_xmp || !self.xmp(packet)? {
                // Hidden text would be shown as text, so it becomes a private chunk.
                self.patch(at + 4, b"prVt".to_vec())?;
                self.hide(data)?;
            }
            let sum = crc32(&self.result(Span::new(at + 4, data.end))?).to_be_bytes();
            if sum != self.array::<4>(data.end)? {
                self.patch(data.end, sum.to_vec())?;
            }
            at = data.end + 4;
        }
        self.hide(Span::new(at, whole.end))
    }

    pub(super) fn gif(&mut self, whole: Span) -> Parsed<()> {
        let colours = |flags: u8| {
            if flags & 0x80 == 0 {
                0
            } else {
                3 << ((flags & 7) + 1)
            }
        };
        let [flags] = self.array(whole.start + 10)?;
        let mut at = whole.start + 13 + colours(flags);
        loop {
            let [kind] = self.array(at)?;
            match kind {
                0x2C => {
                    let [flags] = self.array(at + 9)?;
                    at = self.sub_blocks(at + 11 + colours(flags), false)?;
                }
                0x21 => {
                    let [label] = self.array(at + 1)?;
                    let is_kept = match label {
                        0xF9 | 0x01 => true,
                        0xFF => {
                            let name: [u8; 12] = self.array(at + 2)?;
                            [b"\x0BNETSCAPE2.0", b"\x0BANIMEXTS1.0", b"\x0BICCRGBG1012"]
                                .contains(&&name)
                        }
                        _ => false,
                    };
                    // The first block of an application's extension is its name.
                    let start = if label == 0xFF && !is_kept {
                        at + 14
                    } else {
                        at + 2
                    };
                    at = self.sub_blocks(start, !is_kept)?;
                }
                0x3B => {
                    at += 1;
                    break;
                }
                _ => return Err(Stop::Unknown),
            }
        }
        self.hide(Span::new(at, whole.end))
    }

    fn sub_blocks(&mut self, mut at: u64, is_hidden: bool) -> Parsed<u64> {
        loop {
            let [length] = self.array(at)?;
            let block = Span::new(at + 1, at + 1 + u64::from(length));
            if is_hidden {
                self.hide(block)?;
            }
            at = block.end;
            if length == 0 {
                return Ok(at);
            }
        }
    }

    pub(super) fn webp(&mut self, whole: Span) -> Parsed<()> {
        let length = u64::from(u32::from_le_bytes(self.array(whole.start + 4)?));
        let end = whole.start + 8 + length;
        if end > whole.end || length < 4 {
            return Err(Stop::Unknown);
        }
        let mut at = whole.start + 12;
        while at < end {
            let [a, b, c, d, length @ ..] = self.array::<8>(at)?;
            let kind = [a, b, c, d];
            let length = u64::from(u32::from_le_bytes(length));
            let data = Span::new(at + 8, at + 8 + length);
            if data.end > end {
                return Err(Stop::Unknown);
            }
            match &kind {
                b"VP8 " | b"VP8L" | b"VP8X" | b"ANIM" | b"ANMF" | b"ALPH" | b"ICCP" => {}
                b"EXIF" => {
                    let has_name = length > 6 && self.read(data.start, 6)? == EXIF;
                    let skip = if has_name { 6 } else { 0 };
                    self.exif(Span::new(data.start + skip, data.end), 1)?;
                }
                b"XMP " if self.xmp(data)? => {}
                _ => self.hide(data)?,
            }
            at = data.end + length % 2;
        }
        self.hide(Span::new(end, whole.end))
    }
}

/// The checksum of PNG.
fn crc32(bytes: &[u8]) -> u32 {
    !bytes.iter().fold(!0, |mut crc, byte| {
        crc ^= u32::from(*byte);
        for _ in 0..8 {
            crc = if crc & 1 == 1 {
                crc >> 1 ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
        crc
    })
}
