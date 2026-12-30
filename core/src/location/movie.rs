//! QuickTime, MP4 and HEIF: nested boxes, where tables say which part of the file belongs to
//! which track or picture.

use std::io::Result;

use super::{Parsed, Plan, Source, Span, Stop, Table, gaps, invalid, merge};

const MAX_PARTS: usize = 10_000;
const MAX_TRACKS: usize = 100;
/// More than 18 hours with 60 pictures per second. All of it is in memory at once.
const MAX_SAMPLES: usize = 4 << 20;
const MAX_CHUNKS: usize = 1 << 20;
const SPHERICAL: [u8; 16] = [
    0xFF, 0xCC, 0x82, 0x63, 0xF8, 0x55, 0x4A, 0x93, 0x88, 0x14, 0x58, 0x7A, 0x02, 0x52, 0x1F, 0xDD,
];

/// Compressed pictures that have no room for a place, or whose additional data is checked.
/// Single JPEG or PNG pictures, for example, can each bring their own metadata.
const VIDEO_FORMATS: &[&[u8; 4]] = &[
    b"avc1", b"avc2", b"avc3", b"avc4", b"hvc1", b"hev1", b"dva1", b"dvav", b"dvh1", b"dvhe",
    b"vvc1", b"vvi1", b"av01", b"vp08", b"vp09", b"s263", b"h263", b"H263", b"apch", b"apcn",
    b"apcs", b"apco", b"ap4h", b"ap4x", b"aprh", b"aprn",
];

/// Codecs, colours, brightness, stereo and spatial sound.
const SAMPLE_PARTS: &[&[u8; 4]] = &[
    b"avcC",
    b"avcE",
    b"hvcC",
    b"hvcE",
    b"lhvC",
    b"vvcC",
    b"av1C",
    b"vpcC",
    b"dvcC",
    b"dvvC",
    b"dvwC",
    b"d263",
    b"glbl",
    b"SMI ",
    b"esds",
    b"colr",
    b"pasp",
    b"clap",
    b"fiel",
    b"gama",
    b"mdcv",
    b"clli",
    b"cclv",
    b"amve",
    b"SmDm",
    b"CoLL",
    b"vexu",
    b"hfov",
    b"st3d",
    b"sv3d",
    b"btrt",
    b"auxi",
    b"ccst",
    b"alph",
    b"chrm",
    b"dOps",
    b"dac3",
    b"dec3",
    b"dac4",
    b"alac",
    b"dfLa",
    b"chan",
    b"chnl",
    b"mhaC",
    b"mhaP",
    b"srat",
    b"SA3D",
    b"pcmC",
    b"dapa",
    b"ddts",
    b"damr",
    b"frma",
    b"enda",
    b"mp4a",
    b"\0\0\0\0",
];

const STABLE_TABLES: &[&[u8; 4]] = &[
    b"stts", b"ctts", b"cslg", b"stsc", b"stsz", b"stz2", b"stco", b"co64", b"stss", b"stps",
    b"sdtp", b"subs", b"stsh", b"padb",
];

const PICTURE_PROPERTIES: &[&[u8; 4]] = &[
    b"ispe", b"colr", b"pixi", b"irot", b"imir", b"clap", b"pasp", b"hvcC", b"lhvC", b"av1C",
    b"avcC", b"vvcC", b"jpgC", b"auxC", b"rloc", b"clli", b"mdcv", b"cclv", b"amve", b"a1op",
    b"a1lx", b"lsel", b"tols", b"oinf", b"cmin", b"cmex", b"iscl", b"rref", b"reve", b"ndwt",
    b"uncC", b"cmpd",
];

const PICTURE_ITEMS: &[&[u8; 4]] = &[
    b"hvc1", b"hev1", b"lhv1", b"av01", b"avc1", b"vvc1", b"j2k1", b"unci", b"grid", b"iovl",
    b"iden", b"tmap",
];

/// Descriptions of a whole video that players and photo libraries use.
const KEYS: &[&str] = &[
    "com.android.capture.fps",
    "com.android.version",
    "com.android.video.temporal_layers_count",
    "com.apple.quicktime.camera.focal_length.35mm_equivalent",
    "com.apple.quicktime.camera.lens_model",
    "com.apple.quicktime.content.identifier",
    "com.apple.quicktime.creationdate",
    "com.apple.quicktime.full-frame-rate-playback-intent",
    "com.apple.quicktime.live-photo.auto",
    "com.apple.quicktime.live-photo.vitality-score",
    "com.apple.quicktime.live-photo.vitality-scoring-version",
    "com.apple.quicktime.make",
    "com.apple.quicktime.model",
    "com.apple.quicktime.software",
    "com.apple.quicktime.spatial.aggressors-seen",
    "com.apple.quicktime.spatial.format-version",
];

/// The same for a track with values over time.
const TIMED_KEYS: &[&str] = &[
    "com.apple.quicktime.detected-cat-body",
    "com.apple.quicktime.detected-cat-head",
    "com.apple.quicktime.detected-dog-body",
    "com.apple.quicktime.detected-dog-head",
    "com.apple.quicktime.detected-face",
    "com.apple.quicktime.detected-face.face-id",
    "com.apple.quicktime.detected-face.roll-angle",
    "com.apple.quicktime.detected-face.yaw-angle",
    "com.apple.quicktime.detected-human-body",
    "com.apple.quicktime.detected-human-full-body",
    "com.apple.quicktime.detected-salient-object",
    "com.apple.quicktime.live-photo-info",
    "com.apple.quicktime.live-photo-still-image-transform",
    "com.apple.quicktime.live-photo-still-image-transform-reference-dimensions",
    "com.apple.quicktime.scene-illuminance",
    "com.apple.quicktime.still-image-time",
    "com.apple.quicktime.video-orientation",
];

/// A file that these four letters begin, after the length of the first box.
pub(super) fn is_start(kind: &[u8]) -> bool {
    [
        b"ftyp", b"moov", b"mdat", b"wide", b"free", b"skip", b"pnot",
    ]
    .iter()
    .any(|known| kind.starts_with(*known))
}

struct Part {
    kind: [u8; 4],
    start: u64,
    body: Span,
}

/// What belongs into the big data boxes.
#[derive(Default)]
struct Contents {
    kept: Vec<Span>,
    hidden: Vec<Span>,
    is_known: bool,
}

struct Track {
    id: u32,
    is_kept: bool,
    /// References to other tracks.
    links: Vec<Part>,
}

struct Item {
    kind: [u8; 4],
    is_xmp: bool,
    extents: Vec<Span>,
}

impl Plan<'_> {
    /// Returns where the last box ends. Something else may follow there.
    pub(super) fn boxes(&mut self, whole: Span, depth: u32) -> Parsed<u64> {
        if depth > super::MAX_DEPTH {
            return Err(Stop::Unknown);
        }
        let mut contents = Contents::default();
        let mut data = Vec::new();
        let mut parts = Vec::new();
        let mut at = whole.start;
        while whole.end - at >= 8 {
            let Some(part) = self.part(at, whole.end)? else {
                break;
            };
            at = part.body.end;
            parts.push(part);
            if parts.len() > MAX_PARTS {
                return Err(Stop::Unknown);
            }
        }
        let count = |kind: &[u8; 4]| parts.iter().filter(|part| part.kind == *kind).count();
        if count(b"moov") > 1 || count(b"meta") > 1 {
            return Err(Stop::Unknown);
        }
        for part in &parts {
            match &part.kind {
                b"ftyp" => {}
                b"mdat" => data.push(part.body),
                b"moov" => self.moov(part, whole.start, &mut contents)?,
                b"meta" => self.pictures_in(part, whole.start, &mut contents)?,
                // A motion photo.
                b"mpvd" => {
                    let end = self.boxes(part.body, depth + 1)?;
                    self.hide(Span::new(end, part.body.end))?;
                }
                // In pieces, or the parts of a stream.
                b"moof" | b"mfra" | b"sidx" | b"styp" | b"ssix" | b"prft" => {
                    return Err(Stop::Unknown);
                }
                _ => self.free(part)?,
            }
        }
        if !contents.is_known {
            return Err(Stop::Unknown);
        }
        self.fill(&data, contents)?;
        Ok(at)
    }

    /// Hides everything in the data boxes that nothing refers to.
    fn fill(&mut self, data: &[Span], contents: Contents) -> Parsed<()> {
        let kept = merge(contents.kept);
        let hidden = merge(contents.hidden);
        let is_inside = |span: &Span| data.iter().any(|part| part.contains(*span));
        if super::collides(&kept, &hidden) {
            return Err(Stop::Unknown);
        }
        for span in kept.iter().chain(&hidden) {
            // Two boxes next to each other have a header between them.
            self.step()?;
            if !is_inside(span) {
                return Err(Stop::Unknown);
            }
        }
        let known = super::join(&kept, hidden.clone());
        for part in data {
            let from = known.partition_point(|span| span.end <= part.start);
            let inside = known.iter().skip(from);
            let inside = inside.take_while(|span| span.start < part.end).copied();
            for gap in gaps(*part, inside.collect()) {
                self.hide(gap)?;
            }
        }
        self.samples.extend(hidden);
        Ok(())
    }

    /// `None` if there is no box.
    fn part(&mut self, start: u64, end: u64) -> Parsed<Option<Part>> {
        let [a, b, c, d, kind @ ..] = self.array::<8>(start)?;
        let is_kind = |b: &u8| b.is_ascii_graphic() || matches!(b, b' ' | 0xA9);
        let (header, length) = match u32::from_be_bytes([a, b, c, d]) {
            0 => (8, end - start),
            1 if end - start >= 16 => (16, u64::from_be_bytes(self.array(start + 8)?)),
            length => (8, u64::from(length)),
        };
        if !kind.iter().all(is_kind) || length < header || length > end - start {
            return Ok(None);
        }
        Ok(Some(Part {
            kind,
            start,
            body: Span::new(start + header, start + length),
        }))
    }

    /// The boxes in a box. They have to fill it.
    fn parts(&mut self, body: Span) -> Parsed<Vec<Part>> {
        let mut parts = Vec::new();
        let mut at = body.start;
        while body.end.saturating_sub(at) >= 8 {
            let part = match self.part(at, body.end)? {
                Some(part) => part,
                // The end of a list in QuickTime.
                None if self.array::<8>(at)? == [0, 0, 0, 8, 0, 0, 0, 0] => Part {
                    kind: [0; 4],
                    start: at,
                    body: Span::new(at + 8, at + 8),
                },
                None => return Err(Stop::Unknown),
            };
            at = part.body.end;
            parts.push(part);
            if parts.len() > MAX_PARTS {
                return Err(Stop::Unknown);
            }
        }
        self.hide(Span::new(at, body.end))?;
        Ok(parts)
    }

    fn free(&mut self, part: &Part) -> Parsed<()> {
        if ![b"free", b"skip", b"wide"].contains(&&part.kind) {
            self.patch(part.start + 4, b"free".to_vec())?;
        }
        self.hide(part.body)
    }

    fn moov(&mut self, moov: &Part, base: u64, contents: &mut Contents) -> Parsed<()> {
        contents.is_known = true;
        let mut tracks = Vec::new();
        for part in self.parts(moov.body)? {
            match &part.kind {
                b"mvhd" | b"iods" => {}
                b"trak" => {
                    tracks.push(self.track(&part, base, contents)?);
                    if tracks.len() > MAX_TRACKS {
                        return Err(Stop::Unknown);
                    }
                }
                b"meta" => self.descriptions(&part)?,
                // In pieces, or compressed.
                b"mvex" | b"cmov" => return Err(Stop::Unknown),
                _ => self.free(&part)?,
            }
        }
        let is_kept = |id: u32| tracks.iter().any(|track| track.id == id && track.is_kept);
        for link in tracks.iter().flat_map(|track| &track.links) {
            let ids = self.read(link.body.start, link.body.len())?;
            let mut ids = ids.as_chunks::<4>().0.iter();
            if !ids.all(|id| *id == [0; 4] || is_kept(u32::from_be_bytes(*id))) {
                self.free(link)?;
            }
        }
        Ok(())
    }

    fn track(&mut self, trak: &Part, base: u64, contents: &mut Contents) -> Parsed<Track> {
        let mark = self.mark();
        let parts = self.parts(trak.body)?;
        let header = only(&parts, b"tkhd")?;
        let [version] = self.array(header.body.start)?;
        let id = header.body.start + if version == 1 { 20 } else { 12 };
        let id = u32::from_be_bytes(self.array(id)?);
        let media = self.parts(only(&parts, b"mdia")?.body)?;
        let handler = only(&media, b"hdlr")?;
        let kind = self.array::<4>(handler.body.start + 8)?;
        let info = self.parts(only(&media, b"minf")?.body)?;
        let table = only(&info, b"stbl")?;
        let tables = self.parts(table.body)?;
        let entries = only(&tables, b"stsd")?;

        let mut frame = None;
        let is_kept = match &kind {
            b"vide" | b"auxv" | b"pict" => {
                self.video_entries(entries)?;
                self.stream_data(entries, table.body, base)?;
                true
            }
            b"soun" => {
                frame = self.sound_entries(entries)?;
                true
            }
            b"tmcd" => self.time_codes(entries)?,
            b"meta" => self.timed_keys(entries)?,
            _ => false,
        };
        if !is_kept {
            self.undo(mark);
            self.patch(trak.start + 4, b"free".to_vec())?;
            // Not through `hide`: the tables have to be inside a hidden part.
            self.ranges.push(trak.body);
            self.tables.push(Table {
                base,
                span: table.body,
            });
            contents
                .hidden
                .extend(self.samples_of(table.body, base, None)?);
            return Ok(Track {
                id,
                is_kept,
                links: Vec::new(),
            });
        }
        contents
            .kept
            .extend(self.samples_of(table.body, base, frame)?);

        let mut links = Vec::new();
        for part in parts {
            match &part.kind {
                b"tkhd" | b"edts" | b"mdia" | b"tapt" => {}
                b"tref" => links = self.parts(part.body)?,
                b"meta" => self.descriptions(&part)?,
                b"uuid" if part.body.len() > 16 && self.array(part.body.start)? == SPHERICAL => {
                    let text = Span::new(part.body.start + 16, part.body.end);
                    if !self.xmp(text)? {
                        self.free(&part)?;
                    }
                }
                _ => self.free(&part)?,
            }
        }
        for part in &media {
            match &part.kind {
                b"mdhd" | b"minf" | b"elng" => {}
                b"hdlr" => self.handler_name(part)?,
                _ => self.free(part)?,
            }
        }
        for part in &info {
            match &part.kind {
                b"vmhd" | b"smhd" | b"nmhd" | b"gmhd" | b"hmhd" | b"sthd" | b"stbl" => {}
                b"hdlr" => self.handler_name(part)?,
                b"dinf" => self.data_references(part)?,
                _ => self.free(part)?,
            }
        }
        for part in &tables {
            let is_known = match &part.kind {
                b"stsd" => true,
                b"sgpd" | b"sbgp" => {
                    let kind = self.array::<4>(part.body.start + 4)?;
                    [
                        b"roll", b"prol", b"rap ", b"tele", b"sync", b"tscl", b"tsas", b"trif",
                        b"nalm", b"refs", b"vipr", b"linf", b"oinf", b"stsa", b"av1s",
                    ]
                    .contains(&&kind)
                }
                kind => STABLE_TABLES.contains(&kind),
            };
            if !is_known {
                self.free(part)?;
            }
        }
        Ok(Track { id, is_kept, links })
    }

    /// Any program can write any text there.
    fn handler_name(&mut self, handler: &Part) -> Parsed<()> {
        let name = Span::new(handler.body.start + 24, handler.body.end);
        if name.is_empty() {
            return Ok(());
        }
        let text = self.read(name.start, name.len())?;
        if text.iter().any(|byte| *byte != 0) {
            self.patch(name.start, vec![0; text.len()])?;
        }
        Ok(())
    }

    fn data_references(&mut self, info: &Part) -> Parsed<()> {
        for list in self.parts(info.body)? {
            if &list.kind != b"dref" {
                self.free(&list)?;
                continue;
            }
            for entry in self.parts(Span::new(list.body.start + 8, list.body.end))? {
                // The content is in another file.
                if self.array::<4>(entry.body.start)?[3] & 1 == 0 {
                    return Err(Stop::Unknown);
                }
                self.hide(Span::new(entry.body.start + 4, entry.body.end))?;
            }
        }
        Ok(())
    }

    fn entries(&mut self, list: &Part) -> Parsed<Vec<Part>> {
        self.parts(Span::new(list.body.start + 8, list.body.end))
    }

    fn video_entries(&mut self, list: &Part) -> Parsed<()> {
        for entry in self.entries(list)? {
            let details = Span::new(entry.body.start + 78, entry.body.end);
            let is_known = VIDEO_FORMATS.contains(&&entry.kind)
                || (&entry.kind == b"mp4v" && self.is_mpeg4(details)?);
            if !is_known {
                return Err(Stop::Unknown);
            }
            self.sample_parts(details)?;
        }
        Ok(())
    }

    /// The same name also stands for MPEG-2 and for single JPEG pictures.
    fn is_mpeg4(&mut self, details: Span) -> Parsed<bool> {
        const VISUAL: u8 = 0x20;
        for part in self.parts(details)? {
            if &part.kind != b"esds" {
                continue;
            }
            let bytes = self.read(part.body.start, part.body.len())?;
            let bytes = bytes.get(4..).unwrap_or_default();
            // The stream has an id and flags, which stand for additional fields.
            let config = match description(bytes, 3) {
                Some([_, _, 0, rest @ ..]) => description(rest, 4),
                _ => None,
            };
            return Ok(config.and_then(<[u8]>::first) == Some(&VISUAL));
        }
        Ok(false)
    }

    /// Some cameras write the place between the compressed pictures. Taking it out would
    /// change the length, so such a film is not understood. They repeat it all the time, so
    /// the pictures where playing can start are enough.
    fn stream_data(&mut self, list: &Part, table: Span, base: u64) -> Parsed<()> {
        let mut format = None;
        for entry in self.entries(list)? {
            for part in self.parts(Span::new(entry.body.start + 78, entry.body.end))? {
                let (codec, at) = match &part.kind {
                    b"avcC" => (Codec::H264, 4),
                    b"hvcC" => (Codec::Hevc, 21),
                    _ => continue,
                };
                let [size] = self.array(part.body.start + at)?;
                let found = (codec, u64::from(size & 3) + 1);
                if format.replace(found).is_some_and(|other| other != found) {
                    return Err(Stop::Unknown);
                }
                if codec == Codec::Hevc {
                    self.stream_header(part.body)?;
                }
            }
        }
        let Some((codec, size)) = format else {
            let is_checked = |entry: &Part| {
                [b"avc", b"hvc", b"hev", b"dva", b"dvh"]
                    .iter()
                    .any(|kind| entry.kind.starts_with(*kind))
            };
            // Without its settings the stream could not be read.
            return if self.entries(list)?.iter().any(is_checked) {
                Err(Stop::Unknown)
            } else {
                Ok(())
            };
        };
        self.count_table(table)?;
        for sample in start_samples(self.source, table, base).map_err(unknown_if_invalid)? {
            let mut at = sample.start;
            while at < sample.end {
                let length = self.read(at, size)?;
                let length = length.iter().fold(0, |sum, b| sum << 8 | u64::from(*b));
                let unit = Span::new(at + size, at + size + length);
                if unit.end > sample.end {
                    return Err(Stop::Unknown);
                }
                if !unit.is_empty() {
                    self.stream_unit(codec, unit)?;
                }
                at = unit.end;
            }
        }
        Ok(())
    }

    fn stream_header(&mut self, header: Span) -> Parsed<()> {
        let [lists] = self.array(header.start + 22)?;
        let mut at = header.start + 23;
        for _ in 0..lists {
            let [_, high, low] = self.array(at)?;
            at += 3;
            for _ in 0..u16::from_be_bytes([high, low]) {
                let length = u16::from_be_bytes(self.array(at)?);
                let unit = Span::new(at + 2, at + 2 + u64::from(length));
                if unit.end > header.end {
                    return Err(Stop::Unknown);
                }
                if !unit.is_empty() {
                    self.stream_unit(Codec::Hevc, unit)?;
                }
                at = unit.end;
            }
        }
        Ok(())
    }

    fn stream_unit(&mut self, codec: Codec, unit: Span) -> Parsed<()> {
        let [kind] = self.array(unit.start)?;
        let header = match (codec, kind & 0x1F, kind >> 1 & 0x3F) {
            (Codec::H264, 6, _) => 1,
            (Codec::Hevc, _, 39 | 40) => 2,
            _ => return Ok(()),
        };
        let bytes = self.read(unit.start, unit.len())?;
        let messages = bytes.get(header..).ok_or(Stop::Unknown)?;
        if are_messages_known(messages) {
            Ok(())
        } else {
            Err(Stop::Unknown)
        }
    }

    fn sample_parts(&mut self, body: Span) -> Parsed<()> {
        if body.start > body.end {
            return Err(Stop::Unknown);
        }
        for part in self.parts(body)? {
            if &part.kind == b"wave" {
                for part in self.parts(part.body)? {
                    if !SAMPLE_PARTS.contains(&&part.kind) {
                        self.free(&part)?;
                    }
                }
            } else if !SAMPLE_PARTS.contains(&&part.kind) {
                self.free(&part)?;
            }
        }
        Ok(())
    }

    /// Returns bytes per number of samples, for sound where the tables do not tell.
    fn sound_entries(&mut self, list: &Part) -> Parsed<Option<(u64, u64)>> {
        let mut frame = None;
        for entry in self.entries(list)? {
            let start = entry.body.start;
            let version = u16::from_be_bytes(self.array(start + 8)?);
            let channels = u64::from(u16::from_be_bytes(self.array(start + 16)?));
            let bits = u64::from(u16::from_be_bytes(self.array(start + 18)?));
            frame = Some((channels * bits.div_ceil(8), 1));
            let header = match version {
                0 => 28,
                1 => {
                    // MP4 has a version of its own without the additional fields.
                    let mark = self.mark();
                    let short = Span::new(start + 28, entry.body.end);
                    match self.sample_parts(short) {
                        Ok(()) if !short.is_empty() => continue,
                        Err(Stop::Io(error)) => return Err(Stop::Io(error)),
                        _ => self.undo(mark),
                    }
                    let samples = u32::from_be_bytes(self.array(start + 28)?);
                    let bytes = u32::from_be_bytes(self.array(start + 36)?);
                    if samples != 0 {
                        frame = Some((bytes.into(), samples.into()));
                    }
                    44
                }
                2 => {
                    let bytes = u32::from_be_bytes(self.array(start + 56)?);
                    let samples = u32::from_be_bytes(self.array(start + 60)?);
                    frame = (samples != 0).then_some((bytes.into(), samples.into()));
                    64
                }
                _ => return Err(Stop::Unknown),
            };
            self.sample_parts(Span::new(start + header, entry.body.end))?;
        }
        Ok(frame)
    }

    fn time_codes(&mut self, list: &Part) -> Parsed<bool> {
        for entry in self.entries(list)? {
            if &entry.kind != b"tmcd" {
                return Ok(false);
            }
            // The name of the tape can follow.
            let rest = Span::new(entry.body.start + 26, entry.body.end);
            if !rest.is_empty() {
                for part in self.parts(rest)? {
                    self.free(&part)?;
                }
            }
        }
        Ok(true)
    }

    fn timed_keys(&mut self, list: &Part) -> Parsed<bool> {
        for entry in self.entries(list)? {
            if &entry.kind != b"mebx" {
                return Ok(false);
            }
            for keys in self.parts(Span::new(entry.body.start + 8, entry.body.end))? {
                if &keys.kind != b"keys" {
                    return Ok(false);
                }
                // The kind of these boxes is a number, so `parts` does not fit.
                let mut at = keys.body.start;
                while at < keys.body.end {
                    let length = u64::from(u32::from_be_bytes(self.array(at)?));
                    let key = Span::new(at + 8, at + length);
                    if length < 8 || key.end > keys.body.end {
                        return Err(Stop::Unknown);
                    }
                    for part in self.parts(key)? {
                        let is_known = match &part.kind {
                            b"keyd" => {
                                let name = self.read(part.body.start, part.body.len())?;
                                TIMED_KEYS.iter().any(|known| {
                                    name.strip_prefix(b"mdta") == Some(known.as_bytes())
                                })
                            }
                            b"dtyp" | b"setu" => true,
                            _ => false,
                        };
                        if !is_known {
                            return Ok(false);
                        }
                    }
                    at = key.end;
                }
            }
        }
        Ok(true)
    }

    /// Names and values that apply to a whole film or track.
    fn descriptions(&mut self, meta: &Part) -> Parsed<()> {
        let has_version = meta.body.len() >= 8 && self.array(meta.body.start + 4)? != *b"hdlr";
        let start = meta.body.start + if has_version { 4 } else { 0 };
        let mark = self.mark();
        let parts = match self.parts(Span::new(start, meta.body.end)) {
            Err(Stop::Unknown) => {
                self.undo(mark);
                return self.free(meta);
            }
            parts => parts?,
        };
        let mut allowed = Vec::new();
        for part in parts.iter().filter(|part| &part.kind == b"keys") {
            let mut at = part.body.start + 8;
            while at < part.body.end {
                let length = u64::from(u32::from_be_bytes(self.array(at)?));
                let name = Span::new(at + 8, at + length);
                if length < 8 || name.end > part.body.end || allowed.len() > 500 {
                    return Err(Stop::Unknown);
                }
                let text = self.read(name.start, name.len())?;
                let is_allowed = KEYS.iter().any(|key| key.as_bytes() == text);
                if !is_allowed {
                    self.patch(name.start, vec![b'x'; text.len()])?;
                }
                allowed.push(is_allowed);
                at = name.end;
            }
        }
        for part in &parts {
            match &part.kind {
                b"hdlr" => self.handler_name(part)?,
                b"keys" => {}
                b"ilst" => {
                    let mut at = part.body.start;
                    while part.body.end - at >= 8 {
                        let [a, b, c, d, kind @ ..] = self.array::<8>(at)?;
                        let length = u64::from(u32::from_be_bytes([a, b, c, d]));
                        let value = Part {
                            kind,
                            start: at,
                            body: Span::new(at + 8, at + length),
                        };
                        if length < 8 || value.body.end > part.body.end {
                            return Err(Stop::Unknown);
                        }
                        let number = usize::try_from(u32::from_be_bytes(kind)).unwrap_or(0);
                        let key = number.checked_sub(1).and_then(|n| allowed.get(n));
                        if key != Some(&true) {
                            self.free(&value)?;
                        }
                        at = value.body.end;
                    }
                    self.hide(Span::new(at, part.body.end))?;
                }
                _ => self.free(part)?,
            }
        }
        Ok(())
    }

    fn samples_of(
        &mut self,
        table: Span,
        base: u64,
        frame: Option<(u64, u64)>,
    ) -> Parsed<Vec<Span>> {
        self.count_table(table)?;
        samples(self.source, table, base, frame).map_err(unknown_if_invalid)
    }

    fn count_table(&mut self, table: Span) -> Parsed<()> {
        self.read += table.len();
        if self.read > super::MAX_READ {
            return Err(Stop::Unknown);
        }
        Ok(())
    }

    fn pictures_in(&mut self, meta: &Part, base: u64, contents: &mut Contents) -> Parsed<()> {
        contents.is_known = true;
        let parts = self.parts(Span::new(meta.body.start + 4, meta.body.end))?;
        let list = only(&parts, b"iinf")?;
        let data = parts.iter().find(|part| &part.kind == b"idat");
        let inner = data.map_or(Span::new(0, 0), |part| part.body);
        let mut items = self.items(list.body)?;
        self.places(only(&parts, b"iloc")?.body, base, inner, &mut items)?;
        for part in &parts {
            match &part.kind {
                b"pitm" | b"iinf" | b"iloc" | b"iref" | b"idat" => {}
                b"hdlr" => self.handler_name(part)?,
                b"dinf" => self.data_references(part)?,
                b"iprp" => self.properties(part)?,
                b"grpl" => {
                    for group in self.parts(part.body)? {
                        let known = [
                            b"altr", b"ster", b"pymd", b"eqiv", b"brst", b"tsyn", b"tmap",
                        ];
                        if !known.contains(&&group.kind) {
                            self.free(&group)?;
                        }
                    }
                }
                _ => self.free(part)?,
            }
        }
        for (_, item) in &items {
            let is_kept = self.item(item)?;
            for extent in &item.extents {
                if is_kept {
                    contents.kept.push(*extent);
                } else {
                    self.hide(*extent)?;
                }
            }
        }
        let is_inner = |span: &Span| inner.contains(*span);
        let used: Vec<Span> = contents.kept.iter().copied().filter(is_inner).collect();
        contents.kept.retain(|span| !is_inner(span));
        for gap in gaps(inner, used) {
            self.hide(gap)?;
        }
        Ok(())
    }

    /// Whether anything of it stays.
    fn item(&mut self, item: &Item) -> Parsed<bool> {
        match (&item.kind, item.extents.as_slice()) {
            (b"Exif", [span]) if span.len() > 12 => {
                let skip = u64::from(u32::from_be_bytes(self.array(span.start)?));
                let start = span.start + 4 + skip;
                if start >= span.end {
                    return Ok(false);
                }
                let before = Span::new(span.start + 4, start);
                if self.read(before.start, before.len().min(6))? != b"Exif\0\0" {
                    self.hide(before)?;
                }
                self.exif(Span::new(start, span.end), 1)?;
                Ok(true)
            }
            (b"mime", extents) if item.is_xmp => self.xmp_parts(extents, true),
            (b"jpeg", [span]) => {
                let end = self.jpeg(*span, 1)?;
                self.hide(Span::new(end, span.end))?;
                Ok(true)
            }
            (b"jpeg", _) => Err(Stop::Unknown),
            (kind, _) => Ok(PICTURE_ITEMS.contains(&kind)),
        }
    }

    fn items(&mut self, list: Span) -> Parsed<Vec<(u32, Item)>> {
        let [version] = self.array(list.start)?;
        let start = list.start + if version == 0 { 6 } else { 8 };
        let mut items = Vec::new();
        for part in self.parts(Span::new(start, list.end))? {
            let bytes = self.read(part.body.start, part.body.len())?;
            let [version, _, _, _, rest @ ..] = bytes.as_slice() else {
                return Err(Stop::Unknown);
            };
            let (id, rest) = match (&part.kind, version, rest) {
                (b"infe", 2, [a, b, _, _, rest @ ..]) => {
                    (u32::from(u16::from_be_bytes([*a, *b])), rest)
                }
                (b"infe", 3, [a, b, c, d, _, _, rest @ ..]) => {
                    (u32::from_be_bytes([*a, *b, *c, *d]), rest)
                }
                _ => return Err(Stop::Unknown),
            };
            let [a, b, c, d, texts @ ..] = rest else {
                return Err(Stop::Unknown);
            };
            let mut texts = texts.split(|byte| *byte == 0);
            let name = texts.next().unwrap_or_default().len();
            let is_xmp = texts.next() == Some(b"application/rdf+xml");
            if name > 0 {
                let at = part.body.end - rest.len() as u64 + 4;
                self.patch(at, vec![b'x'; name])?;
            }
            let item = Item {
                kind: [*a, *b, *c, *d],
                is_xmp,
                extents: Vec::new(),
            };
            items.push((id, item));
        }
        Ok(items)
    }

    /// Reads where the items are.
    fn places(
        &mut self,
        list: Span,
        base: u64,
        inner: Span,
        items: &mut [(u32, Item)],
    ) -> Parsed<()> {
        let bytes = self.read(list.start, list.len())?;
        let mut bytes = Numbers(&bytes);
        let version = bytes.next(1)?;
        bytes.next(3)?;
        let sizes = bytes.next(2)?;
        let size = |shift: u32| usize::try_from(sizes >> shift & 15).unwrap_or(0);
        let wide = if version < 2 { 2 } else { 4 };
        if version > 2 {
            return Err(Stop::Unknown);
        }
        for _ in 0..bytes.next(wide)? {
            let id = bytes.next(wide)?;
            let method = if version == 0 { 0 } else { bytes.next(2)? & 15 };
            let is_here = bytes.next(2)? == 0;
            let start = bytes.next(size(4))?;
            let area = match method {
                0 => Span::new(base, self.source.len()),
                1 => inner,
                _ => return Err(Stop::Unknown),
            };
            let item = items.iter_mut().find(|(known, _)| u64::from(*known) == id);
            let mut extents = Vec::new();
            for _ in 0..bytes.next(2)? {
                self.step()?;
                if version > 0 {
                    bytes.next(size(0))?;
                }
                let offset = bytes.next(size(12))?;
                let length = bytes.next(size(8))?;
                let from = area.start.checked_add(start);
                let from = from.and_then(|from| from.checked_add(offset));
                let from = from.ok_or(Stop::Unknown)?;
                let extent = Span::new(from, from.checked_add(length).ok_or(Stop::Unknown)?);
                // A length of 0 can mean the whole file.
                if length == 0 || !area.contains(extent) {
                    return Err(Stop::Unknown);
                }
                extents.push(extent);
            }
            let (Some((_, item)), true) = (item, is_here) else {
                return Err(Stop::Unknown);
            };
            item.extents = extents;
        }
        Ok(())
    }

    fn properties(&mut self, part: &Part) -> Parsed<()> {
        let mut is_known = Vec::new();
        let parts = self.parts(part.body)?;
        for part in parts.iter().filter(|part| &part.kind == b"ipco") {
            for property in self.parts(part.body)? {
                let known = PICTURE_PROPERTIES.contains(&&property.kind);
                is_known.push(known);
                if !known {
                    self.free(&property)?;
                }
            }
        }
        for part in &parts {
            match &part.kind {
                b"ipco" => {}
                b"ipma" => {
                    let bytes = self.read(part.body.start, part.body.len())?;
                    let mut bytes = Numbers(&bytes);
                    let head = bytes.next(4)?;
                    let id = if head >> 24 == 0 { 2 } else { 4 };
                    let wide = if head & 1 == 0 { 1 } else { 2 };
                    for _ in 0..bytes.next(4)? {
                        bytes.next(id)?;
                        for _ in 0..bytes.next(1)? {
                            self.step()?;
                            let link = bytes.next(wide)?;
                            let essential = 1 << (wide * 8 - 1);
                            let number = usize::try_from(link & (essential - 1)).unwrap_or(0);
                            let known = number.checked_sub(1).and_then(|n| is_known.get(n));
                            // The picture could not be shown without it.
                            if link & essential != 0 && known == Some(&false) {
                                return Err(Stop::Unknown);
                            }
                        }
                    }
                }
                _ => self.free(part)?,
            }
        }
        Ok(())
    }
}

fn only<'a>(parts: &'a [Part], kind: &[u8; 4]) -> Parsed<&'a Part> {
    let mut found = parts.iter().filter(|part| part.kind == *kind);
    match (found.next(), found.next()) {
        (Some(part), None) => Ok(part),
        _ => Err(Stop::Unknown),
    }
}

struct Numbers<'a>(&'a [u8]);

impl Numbers<'_> {
    fn next(&mut self, size: usize) -> Parsed<u64> {
        let (number, rest) = self.0.split_at_checked(size).ok_or(Stop::Unknown)?;
        self.0 = rest;
        if size > 8 {
            return Err(Stop::Unknown);
        }
        Ok(number
            .iter()
            .fold(0, |sum, byte| sum << 8 | u64::from(*byte)))
    }
}

/// The samples of a hidden track, from its tables in `table`.
pub(super) fn hidden_samples(source: &mut dyn Source, table: Table) -> Result<Vec<Span>> {
    samples(source, table.span, table.base, None)
}

fn unknown_if_invalid(error: std::io::Error) -> Stop {
    if error.kind() == std::io::ErrorKind::InvalidData {
        Stop::Unknown
    } else {
        Stop::Io(error)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Codec {
    H264,
    Hevc,
}

/// Additional messages of a compressed picture. Free text from an encoder and high dynamic
/// range are fine, everything else that a manufacturer defined could be a place.
fn are_messages_known(escaped: &[u8]) -> bool {
    /// Apple's encoder, x264 and x265.
    const ENCODERS: [[u8; 16]; 3] = [
        *b"\x47\x56\x4A\xDC\x5C\x4C\x43\x3F\x94\xEF\xC5\x11\x3C\xD1\x43\xA8",
        *b"\xDC\x45\xE9\xBD\xE6\xD9\x48\xB7\x96\x2C\xD8\x20\xD9\x23\xEE\xEF",
        *b"\x2C\xA2\xDE\x09\xB5\x17\x47\xDB\xBB\x55\xA4\xFE\x7F\xC2\xFC\x4E",
    ];
    /// Also from Apple's encoder, in every picture. Only with its single byte, no place fits there.
    const FLAG: [u8; 16] = *b"\x03\x87\xF4\x4E\xCD\x0A\x4B\xDC\xA1\x94\x3A\xC3\xD4\x9B\x17\x1F";
    /// Subtitles, HDR10+, Dolby and HDR Vivid.
    const REGISTERED: [[u8; 3]; 4] = [
        [0xB5, 0, 0x31],
        [0xB5, 0, 0x3C],
        [0xB5, 0, 0x3B],
        [0x26, 0, 4],
    ];
    let mut bytes = Vec::with_capacity(escaped.len());
    let mut zeros = 0;
    for byte in escaped {
        if zeros >= 2 && *byte == 3 {
            zeros = 0;
            continue;
        }
        zeros = if *byte == 0 { zeros + 1 } else { 0 };
        bytes.push(*byte);
    }
    // Behind the last message are a single bit and zeros.
    while bytes.last() == Some(&0) {
        bytes.pop();
    }
    let mut rest = bytes.as_slice();
    while !matches!(rest, [] | [0x80]) {
        let (Some(kind), Some(length)) = (number(&mut rest), number(&mut rest)) else {
            return false;
        };
        let Some((message, next)) = rest.split_at_checked(length) else {
            return false;
        };
        let is_known = match kind {
            4 => REGISTERED.iter().any(|known| message.starts_with(known)),
            5 => {
                ENCODERS.iter().any(|known| message.starts_with(known))
                    || (message.len() == 17 && message.starts_with(&FLAG))
            }
            _ => true,
        };
        if !is_known {
            return false;
        }
        rest = next;
    }
    true
}

/// What follows the kind and a length of up to four bytes.
fn description(bytes: &[u8], kind: u8) -> Option<&[u8]> {
    let (_, rest) = bytes.split_first().filter(|(first, _)| **first == kind)?;
    let more = rest.iter().take(3).take_while(|byte| *byte & 0x80 != 0);
    rest.get(more.count() + 1..)
}

fn number(bytes: &mut &[u8]) -> Option<usize> {
    let mut sum = 0;
    loop {
        let (byte, rest) = bytes.split_first()?;
        *bytes = rest;
        sum += usize::from(*byte);
        if *byte != 0xFF {
            return Some(sum);
        }
    }
}

/// Where the samples of a track are, and how long.
struct Samples {
    count: u64,
    /// The length of all of them, or 0 if `sizes` lists each one.
    same: u64,
    sizes: Vec<u32>,
    /// Where each piece starts, and how many samples it has.
    chunks: Vec<(u64, u32)>,
    /// The numbers of those where playing can start. All of them if there is no such list.
    starts: Option<Vec<u32>>,
}

impl Samples {
    fn sizes(&self, from: u64, to: u64) -> Result<impl Iterator<Item = u64>> {
        let index = |at: u64| usize::try_from(at).map_err(|_| invalid());
        let sizes = self.sizes.get(index(from)?..index(to)?);
        Ok(sizes.ok_or_else(invalid)?.iter().copied().map(u64::from))
    }
}

/// A table of numbers. Only one of them is in memory as it is in the file.
fn rows<const N: usize, T>(
    source: &mut dyn Source,
    body: Span,
    skip: u64,
    max: usize,
    read: impl Fn(&[u8; N]) -> T,
) -> Result<Vec<T>> {
    let count = u32::from_be_bytes(array(source, body, skip)?);
    let count = usize::try_from(count).map_err(|_| invalid())?;
    let start = body.start + skip + 4;
    let end = start.checked_add((count as u64).saturating_mul(N as u64));
    if count > max || end.is_none_or(|end| end > body.end) {
        return Err(invalid());
    }
    let mut bytes = vec![0; count * N];
    source.read_at(start, &mut bytes)?;
    Ok(bytes.as_chunks::<N>().0.iter().map(read).collect())
}

fn array<const N: usize>(source: &mut dyn Source, body: Span, skip: u64) -> Result<[u8; N]> {
    if body.start + skip + N as u64 > body.end {
        return Err(invalid());
    }
    let mut bytes = [0; N];
    source.read_at(body.start + skip, &mut bytes)?;
    Ok(bytes)
}

fn read_samples(source: &mut dyn Source, table: Span, base: u64) -> Result<Samples> {
    if table.start > table.end || table.end > source.len() {
        return Err(invalid());
    }
    let (mut sizes, mut runs, mut chunks, mut starts) = (None, None, None, None);
    let (mut at, mut parts) = (table.start, 0);
    while table.end - at >= 8 {
        let [a, b, c, d, kind @ ..] = array::<8>(source, table, at - table.start)?;
        let length = u64::from(u32::from_be_bytes([a, b, c, d])).max(8);
        parts += 1;
        if length > table.end - at || parts > MAX_PARTS {
            return Err(invalid());
        }
        let body = Span::new(at + 8, at + length);
        at += length;
        let place = match &kind {
            b"stsz" | b"stz2" => &mut sizes,
            b"stsc" => &mut runs,
            b"stco" | b"co64" => &mut chunks,
            b"stss" => &mut starts,
            _ => continue,
        };
        if place.replace((kind, body)).is_some() {
            return Err(invalid());
        }
    }
    let (Some((size_kind, sizes)), Some((_, runs)), Some((chunk_kind, chunks))) =
        (sizes, runs, chunks)
    else {
        return Err(invalid());
    };
    let format = u32::from_be_bytes(array(source, sizes, 4)?);
    let count = u32::from_be_bytes(array(source, sizes, 8)?);
    let same = if size_kind == *b"stsz" { format } else { 0 };
    let sizes = match (&size_kind, format & 0xFF) {
        _ if same != 0 => Vec::new(),
        (b"stsz", _) => rows(source, sizes, 8, MAX_SAMPLES, |b| u32::from_be_bytes(*b))?,
        (_, 16) => rows(source, sizes, 8, MAX_SAMPLES, |b| {
            u16::from_be_bytes(*b).into()
        })?,
        (_, 8) => rows(source, sizes, 8, MAX_SAMPLES, |[b]| (*b).into())?,
        _ => return Err(invalid()),
    };
    let mut chunks = if chunk_kind == *b"co64" {
        rows(source, chunks, 4, MAX_CHUNKS, |b| {
            (u64::from_be_bytes(*b), 0)
        })?
    } else {
        rows(source, chunks, 4, MAX_CHUNKS, |b| {
            (u32::from_be_bytes(*b).into(), 0)
        })?
    };
    let starts = match starts {
        Some((_, starts)) => Some(rows(source, starts, 4, MAX_SAMPLES, |b| {
            u32::from_be_bytes(*b)
        })?),
        None => None,
    };
    let runs = rows(source, runs, 4, MAX_CHUNKS, |b: &[u8; 12]| {
        let [a, b, c, d, e, f, g, h, ..] = *b;
        (
            u32::from_be_bytes([a, b, c, d]),
            u32::from_be_bytes([e, f, g, h]),
        )
    })?;
    let mut runs = runs.iter().peekable();
    let mut in_chunk = 0;
    let mut left = count;
    for (number, (start, samples)) in (1_u32..).zip(&mut chunks) {
        while let Some((_, new)) = runs.next_if(|(first, _)| *first <= number) {
            in_chunk = *new;
        }
        *samples = in_chunk.min(left);
        left -= *samples;
        *start = base.checked_add(*start).ok_or_else(invalid)?;
    }
    if left != 0 {
        return Err(invalid());
    }
    Ok(Samples {
        count: count.into(),
        same: same.into(),
        sizes,
        chunks,
        starts,
    })
}

fn samples(
    source: &mut dyn Source,
    table: Span,
    base: u64,
    frame: Option<(u64, u64)>,
) -> Result<Vec<Span>> {
    let all = read_samples(source, table, base)?;
    let mut done = 0;
    let mut spans = Vec::with_capacity(all.chunks.len());
    for (start, samples) in all.chunks.iter().copied() {
        let samples = u64::from(samples);
        let length = if all.same == 0 {
            all.sizes(done, done + samples)?.sum()
        } else {
            let real = frame.map_or(0, |(bytes, per)| {
                samples.div_ceil(per.max(1)).saturating_mul(bytes)
            });
            samples
                .saturating_mul(all.same)
                .max(if all.same == 1 { real } else { 0 })
        };
        done += samples;
        let end = start.checked_add(length).ok_or_else(invalid)?;
        spans.push(Span::new(start, end));
    }
    Ok(merge(spans))
}

/// The first sample, and all others where playing can start.
fn start_samples(source: &mut dyn Source, table: Span, base: u64) -> Result<Vec<Span>> {
    let all = read_samples(source, table, base)?;
    if all.same != 0 && all.count > super::MAX_STEPS {
        return Err(invalid());
    }
    let mut starts = all.starts.as_ref().map(|starts| starts.iter().peekable());
    let mut spans = Vec::new();
    let mut number = 0;
    for (start, samples) in all.chunks.iter().copied() {
        let mut at = start;
        for _ in 0..samples {
            let length = match all.same {
                0 => all.sizes(number, number + 1)?.sum(),
                same => same,
            };
            number += 1;
            let is_start = starts.as_mut().is_none_or(|starts| {
                while starts
                    .next_if(|start| u64::from(**start) < number)
                    .is_some()
                {}
                starts
                    .next_if(|start| u64::from(**start) == number)
                    .is_some()
            });
            let end = at.checked_add(length).ok_or_else(invalid)?;
            if is_start || number == 1 {
                spans.push(Span::new(at, end));
            }
            at = end;
        }
    }
    Ok(spans)
}
