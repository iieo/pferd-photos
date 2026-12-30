//! EXIF, TIFF, DNG and the maker notes of Apple. All of them are lists of tagged values.

use super::{Parsed, Plan, Span, Stop, gaps};

const MAX_ENTRIES: u64 = 2000;
const MAX_IFDS: usize = 200;
const ENTRY: u64 = 12;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    /// A photo's metadata.
    Exif,
    /// A whole file, where the pixels are also found through tags.
    File,
    AppleNotes,
}

/// What a picture needs to be shown and what a camera says about how it was taken. No free
/// text, because it can name a place.
const ALLOWED: &[std::ops::RangeInclusive<u16>] = &[
    1..=2,           // Interoperability
    0xFE..=0xFF,     // Kind of picture
    0x100..=0x10A,   // Size, compression, fill order
    0x10F..=0x112,   // Maker, model, strips, orientation
    0x115..=0x11C,   // Samples, resolution, planes
    0x120..=0x125,   // Free space, grey values, fax options
    0x128..=0x128,   // Unit of the resolution
    0x12D..=0x12D,   // Transfer function
    0x131..=0x132,   // Software, date
    0x13D..=0x145,   // Predictor, white point, colours, tiles
    0x14C..=0x14E,   // Inks
    0x152..=0x156,   // Extra samples and their format
    0x15B..=0x15B,   // JPEG tables
    0x200..=0x214,   // Thumbnail, YCbCr
    0x2BC..=0x2BC,   // XMP, cleaned separately
    0x301..=0x303,   // Gamma, colour profile
    0x828D..=0x828E, // Colour filter
    0x829A..=0x829D, // Exposure time, aperture
    0x8769..=0x8769, // Exif
    0x8773..=0x8773, // Colour profile
    0x8822..=0x8822,
    0x8827..=0x8828,
    0x8830..=0x8835, // Sensitivity
    0x9000..=0x9012, // Version, dates, time zone
    0x9101..=0x9102,
    0x9201..=0x920A, // Exposure, flash, focal length
    0x9214..=0x9214,
    0x9290..=0x9292, // Fractions of a second
    0xA000..=0xA003,
    0xA005..=0xA005, // Interoperability
    0xA20B..=0xA217, // Sensor
    0xA300..=0xA40A, // Scene, zoom, contrast
    0xA40C..=0xA40C,
    0xA432..=0xA434, // Lens
    0xA460..=0xA462, // Composite picture
    0xA500..=0xA500, // Gamma
    0xC612..=0xC633, // DNG: colours and levels
    0xC635..=0xC635,
    0xC65A..=0xC65C,
    0xC68D..=0xC692,
    0xC6BF..=0xC6C5,
    0xC6F3..=0xC6F4,
    0xC6F6..=0xC6FE,
    0xC714..=0xC741, // DNG: previews, digests of pixels, corrections
    0xC74E..=0xC789,
    0xC791..=0xC793,
    0xC7A3..=0xC7AA,
    0xC7B5..=0xC7B5,
    0xC7E9..=0xC7EE, // DNG: depth map
    0xCD2C..=0xCD4F, // DNG: masks, HDR
];

/// Live Photo, kind of HDR and how much brighter it gets. Nobody has documented the rest.
const APPLE_ALLOWED: [u16; 7] = [0x01, 0x0A, 0x0E, 0x14, 0x17, 0x21, 0x30];
/// The name that joins the two halves of a Live Photo.
const APPLE_CONTENT_ID: u16 = 0x11;

const EXIF: u16 = 0x8769;
const INTEROP: u16 = 0xA005;
const SUB_IFDS: u16 = 0x14A;
const MAKER_NOTE: u16 = 0x927C;
const XMP: u16 = 0x2BC;
const DNG_VERSION: u16 = 0xC612;

struct Ifds {
    kind: Kind,
    is_little: bool,
    /// Offsets count from here.
    whole: Span,
    seen: Vec<u64>,
    keep: Vec<Span>,
    maker_notes: Vec<Span>,
    is_dng: bool,
}

struct Entry {
    tag: u16,
    kind: u16,
    count: u64,
    /// Where the value is, in the entry itself or elsewhere.
    value: Span,
    bytes: [u8; 12],
}

impl Ifds {
    const fn new(kind: Kind, whole: Span, is_little: bool) -> Self {
        Self {
            kind,
            is_little,
            whole,
            seen: Vec::new(),
            keep: Vec::new(),
            maker_notes: Vec::new(),
            is_dng: false,
        }
    }

    const fn u16(&self, bytes: [u8; 2]) -> u16 {
        if self.is_little {
            u16::from_le_bytes(bytes)
        } else {
            u16::from_be_bytes(bytes)
        }
    }

    const fn u32(&self, bytes: [u8; 4]) -> u64 {
        if self.is_little {
            u32::from_le_bytes(bytes) as u64
        } else {
            u32::from_be_bytes(bytes) as u64
        }
    }

    fn at(&self, offset: u64) -> u64 {
        self.whole.start.saturating_add(offset)
    }

    fn is_allowed(&self, tag: u16) -> bool {
        match self.kind {
            Kind::AppleNotes => tag == APPLE_CONTENT_ID || APPLE_ALLOWED.contains(&tag),
            _ => ALLOWED.iter().any(|range| range.contains(&tag)),
        }
    }
}

const fn size_of(kind: u16) -> Option<u64> {
    match kind {
        1 | 2 | 6 | 7 => Some(1),
        3 | 8 => Some(2),
        4 | 9 | 11 | 13 => Some(4),
        5 | 10 | 12 => Some(8),
        _ => None,
    }
}

impl Plan<'_> {
    /// The metadata inside another file. If it cannot be read it disappears as a whole.
    pub(super) fn exif(&mut self, whole: Span, depth: u32) -> Parsed<()> {
        let mark = self.mark();
        match self.tiff(whole, Kind::Exif, depth) {
            Err(Stop::Unknown) => {
                self.undo(mark);
                self.hide(whole)
            }
            other => other,
        }
    }

    pub(super) fn tiff_file(&mut self, whole: Span) -> Parsed<()> {
        self.tiff(whole, Kind::File, 0)
    }

    fn tiff(&mut self, whole: Span, kind: Kind, depth: u32) -> Parsed<()> {
        let [a, b, c, d, offset @ ..] = self.array::<8>(whole.start)?;
        let is_little = match (a, b) {
            (b'I', b'I') => true,
            (b'M', b'M') => false,
            _ => return Err(Stop::Unknown),
        };
        let mut ifds = Ifds::new(kind, whole, is_little);
        if ifds.u16([c, d]) != 42 {
            return Err(Stop::Unknown);
        }
        ifds.keep.push(Span::new(whole.start, whole.start + 8));
        let first = ifds.u32(offset);
        self.chain(&mut ifds, first, depth)?;
        let notes = std::mem::take(&mut ifds.maker_notes);
        // Raw formats of the makers need their notes to be developed, and nobody knows what
        // else is in there.
        if kind == Kind::File && !notes.is_empty() && !ifds.is_dng {
            return Err(Stop::Unknown);
        }
        self.hide_rest(ifds)
    }

    fn hide_rest(&mut self, ifds: Ifds) -> Parsed<()> {
        for gap in gaps(ifds.whole, ifds.keep) {
            self.hide(gap)?;
        }
        Ok(())
    }

    fn chain(&mut self, ifds: &mut Ifds, first: u64, depth: u32) -> Parsed<()> {
        if depth > super::MAX_DEPTH {
            return Err(Stop::Unknown);
        }
        let mut next = first;
        while next != 0 {
            if ifds.seen.contains(&next) || ifds.seen.len() >= MAX_IFDS {
                return Err(Stop::Unknown);
            }
            ifds.seen.push(next);
            next = self.ifd(ifds, next, depth)?;
        }
        Ok(())
    }

    /// Returns where the next list starts, or 0.
    fn ifd(&mut self, ifds: &mut Ifds, offset: u64, depth: u32) -> Parsed<u64> {
        let start = ifds.at(offset);
        let count = u64::from(ifds.u16(self.array(start)?));
        let table = Span::new(start, start + 2 + count * ENTRY + 4);
        if count == 0 || count > MAX_ENTRIES || !ifds.whole.contains(table) {
            return Err(Stop::Unknown);
        }
        ifds.keep.push(table);
        let mut kept: Vec<Entry> = Vec::new();
        for n in 0..count {
            let at = start + 2 + n * ENTRY;
            let bytes: [u8; 12] = self.array(at)?;
            let [a, b, c, d, e, f, g, h, value @ ..] = bytes;
            let (tag, kind) = (ifds.u16([a, b]), ifds.u16([c, d]));
            let count = ifds.u32([e, f, g, h]);
            let len = size_of(kind).and_then(|size| size.checked_mul(count));
            let value = match len {
                Some(len) if len <= 4 => Span::new(at + 8, at + 8 + len),
                Some(len) => {
                    let from = ifds.at(ifds.u32(value));
                    Span::new(from, from.saturating_add(len))
                }
                None => continue,
            };
            let entry = Entry {
                tag,
                kind,
                count,
                value,
                bytes,
            };
            if self.keep_entry(ifds, &entry, depth)? {
                kept.push(entry);
            }
        }
        self.pictures(ifds, &kept, depth)?;
        let next: [u8; 4] = self.array(table.end - 4)?;
        if kept.len() as u64 != count {
            let number = u16::try_from(kept.len()).map_err(|_| Stop::Unknown)?;
            let mut new = if ifds.is_little {
                number.to_le_bytes().to_vec()
            } else {
                number.to_be_bytes().to_vec()
            };
            kept.iter().for_each(|entry| new.extend(entry.bytes));
            new.extend(next);
            new.resize(usize::try_from(table.len()).map_err(|_| Stop::Unknown)?, 0);
            // Values inside the table move along with their entries.
            self.patch(start, new)?;
        }
        Ok(ifds.u32(next))
    }

    fn keep_entry(&mut self, ifds: &mut Ifds, entry: &Entry, depth: u32) -> Parsed<bool> {
        let is_inside = ifds.whole.contains(entry.value) && !entry.value.is_empty();
        if !is_inside {
            return Ok(false);
        }
        match entry.tag {
            MAKER_NOTE if ifds.kind != Kind::AppleNotes => {
                ifds.maker_notes.push(entry.value);
                let is_kept = self.apple_notes(entry.value, depth)?;
                if is_kept {
                    ifds.keep.push(entry.value);
                }
                return Ok(is_kept);
            }
            SUB_IFDS if ifds.kind == Kind::File => {
                for offset in self.numbers(ifds, entry)? {
                    self.chain(ifds, offset, depth + 1)?;
                }
            }
            EXIF | INTEROP if ifds.kind != Kind::AppleNotes => {
                let [offset] = self.numbers(ifds, entry)?[..] else {
                    return Err(Stop::Unknown);
                };
                self.chain(ifds, offset, depth + 1)?;
            }
            XMP if ifds.kind != Kind::AppleNotes => {
                if !self.xmp(entry.value)? {
                    return Ok(false);
                }
            }
            APPLE_CONTENT_ID if ifds.kind == Kind::AppleNotes => {
                let text = self.read(entry.value.start, entry.value.len().min(100))?;
                let is_id = |b: &u8| b.is_ascii_hexdigit() || matches!(b, b'-' | 0);
                if !text.iter().all(is_id) || entry.value.len() > 100 {
                    return Ok(false);
                }
            }
            tag => {
                if !ifds.is_allowed(tag) {
                    return Ok(false);
                }
                ifds.is_dng |= tag == DNG_VERSION;
            }
        }
        ifds.keep.push(entry.value);
        Ok(true)
    }

    fn numbers(&mut self, ifds: &Ifds, entry: &Entry) -> Parsed<Vec<u64>> {
        if entry.count > 1 << 20 {
            return Err(Stop::Unknown);
        }
        let bytes = self.read(entry.value.start, entry.value.len())?;
        match entry.kind {
            3 => Ok(bytes
                .as_chunks::<2>()
                .0
                .iter()
                .map(|b| u64::from(ifds.u16(*b)))
                .collect()),
            4 | 13 => Ok(bytes
                .as_chunks::<4>()
                .0
                .iter()
                .map(|b| ifds.u32(*b))
                .collect()),
            _ => Err(Stop::Unknown),
        }
    }

    /// The parts that offsets and lengths in separate tags point to: thumbnails, strips and
    /// tiles.
    fn pictures(&mut self, ifds: &mut Ifds, entries: &[Entry], depth: u32) -> Parsed<()> {
        if ifds.kind == Kind::AppleNotes {
            return Ok(());
        }
        for (offsets, lengths) in [
            (0x201, 0x202),
            (0x111, 0x117),
            (0x144, 0x145),
            (0x120, 0x121),
        ] {
            let find = |tag: u16| entries.iter().find(|entry| entry.tag == tag);
            let (Some(offsets), Some(lengths)) = (find(offsets), find(lengths)) else {
                continue;
            };
            let is_thumbnail = offsets.tag == 0x201;
            let offsets = self.numbers(ifds, offsets)?;
            let lengths = self.numbers(ifds, lengths)?;
            if offsets.len() != lengths.len() {
                return Err(Stop::Unknown);
            }
            for (offset, length) in offsets.into_iter().zip(lengths) {
                let from = ifds.at(offset);
                let part = Span::new(from, from.saturating_add(length));
                if !ifds.whole.contains(part) {
                    return Err(Stop::Unknown);
                }
                ifds.keep.push(part);
                // Small previews are complete JPEG files with metadata of their own.
                if length > 4 && self.array::<3>(from)? == [0xFF, 0xD8, 0xFF] {
                    let end = self.jpeg(part, depth + 1)?;
                    if is_thumbnail {
                        self.hide(Span::new(end, part.end))?;
                    }
                }
            }
        }
        Ok(())
    }

    /// Keeps the few fields that are known. `false` if these are not Apple's notes.
    fn apple_notes(&mut self, notes: Span, depth: u32) -> Parsed<bool> {
        const HEADER: &[u8] = b"Apple iOS\0\0\x01MM";
        if notes.len() < 20 || self.read(notes.start, HEADER.len() as u64)? != HEADER {
            return Ok(false);
        }
        let mark = self.mark();
        let mut ifds = Ifds::new(Kind::AppleNotes, notes, false);
        ifds.keep
            .push(Span::new(notes.start, notes.start + HEADER.len() as u64));
        let done = self
            .chain(&mut ifds, HEADER.len() as u64, depth + 1)
            .and_then(|()| self.hide_rest(ifds));
        match done {
            Ok(()) => Ok(true),
            Err(Stop::Unknown) => {
                self.undo(mark);
                Ok(false)
            }
            Err(error) => Err(error),
        }
    }
}
