//! Takes everything out of a photo or video that could tell where it was taken, before it is
//! encrypted for others.
//!
//! The parsers know what belongs into a file and keep only that. Everything else, such as
//! maker notes, captions and telemetry tracks, is hidden: the bytes stay where they are, but
//! encrypted with a key that only the owner gets. Small changes, for example of a type or a
//! number of entries, are stored with their original bytes. The length never changes and the
//! owner can undo all of it. A file whose structure is unknown or damaged is left as it is
//! and must not be shared.

mod codec;
mod movie;
mod still;
mod tiff;
mod xmp;

use std::io::{Error, ErrorKind, Read, Result, Seek, SeekFrom};

use chacha20::{
    ChaCha20,
    cipher::{KeyIvInit, StreamCipher, StreamCipherSeek},
};

use crate::Key;

/// Together these fit into the owner's private part of the metadata.
const MAX_PATCHES: usize = 200;
const MAX_PATCH_BYTES: usize = 8 << 10;
const MAX_RANGES: usize = 600;
const MAX_TABLES: usize = 32;
/// What the parsers may read and look at, whatever a file claims about itself.
const MAX_READ: u64 = 512 << 20;
const MAX_STEPS: u64 = 40_000_000;
const MAX_BLOCK: u64 = 64 << 20;
const MAX_DEPTH: u32 = 6;

/// A part of the file, from `start` up to but not including `end`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Span {
    pub start: u64,
    pub end: u64,
}

impl Span {
    const fn new(start: u64, end: u64) -> Self {
        Self { start, end }
    }

    const fn len(self) -> u64 {
        self.end.saturating_sub(self.start)
    }

    const fn is_empty(self) -> bool {
        self.end <= self.start
    }

    const fn overlaps(self, other: Self) -> bool {
        self.start < other.end && other.start < self.end
    }

    const fn contains(self, other: Self) -> bool {
        self.start <= other.start && other.end <= self.end
    }
}

/// The sample tables of one track.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Table {
    /// Where the film starts, which is not 0 in a motion photo. Offsets count from there.
    pub base: u64,
    pub span: Span,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Patch {
    pub offset: u64,
    pub bytes: Vec<u8>,
}

impl Patch {
    const fn span(&self) -> Span {
        Span::new(
            self.offset,
            self.offset.saturating_add(self.bytes.len() as u64),
        )
    }
}

/// Changes to a file that keep its length. The same `covers` hide and reveal. Without a key
/// they are erased.
#[derive(Clone, Default)]
pub struct Edits {
    pub patches: Vec<Patch>,
    /// In order and without overlaps, so that no part of the key stream is used twice.
    pub covers: Vec<Span>,
    pub key: Option<Key>,
}

/// What the owner needs to get the original back.
#[derive(Clone, Default)]
pub struct Removed {
    /// The original bytes of the patched places.
    pub patches: Vec<Patch>,
    /// Hidden as a whole.
    pub ranges: Vec<Span>,
    /// Sample tables of hidden tracks, each inside one of `ranges`. The samples they
    /// describe are hidden too. That is shorter than a list of the samples.
    pub tables: Vec<Table>,
    /// Made for this one file and never used again.
    pub key: Option<Key>,
}

pub struct Found {
    pub edits: Edits,
    pub removed: Removed,
    /// `false` if the file is damaged or of an unknown kind. Then nothing is changed, and it
    /// may contain a location.
    pub is_clean: bool,
}

/// Random access to a file. An implementation can stop the search by returning an error.
pub trait Source {
    fn len(&self) -> u64;

    fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Fills `buffer` completely or fails.
    fn read_at(&mut self, offset: u64, buffer: &mut [u8]) -> Result<()>;
}

pub struct FileSource<R> {
    reader: R,
    len: u64,
}

impl<R: Read + Seek> FileSource<R> {
    pub fn new(mut reader: R) -> Result<Self> {
        let len = reader.seek(SeekFrom::End(0))?;
        Ok(Self { reader, len })
    }
}

impl<R: Read + Seek> Source for FileSource<R> {
    fn len(&self) -> u64 {
        self.len
    }

    fn read_at(&mut self, offset: u64, buffer: &mut [u8]) -> Result<()> {
        self.reader.seek(SeekFrom::Start(offset))?;
        self.reader.read_exact(buffer)
    }
}

/// `key` must be new for every call: it hides different content each time.
pub fn find(source: &mut dyn Source, key: Key) -> Result<Found> {
    search(source, Some(key))
}

/// For copies whose original nobody asks for again. Everything hidden becomes zero. Then
/// `find` has nothing to do in the result, which proves that it is clean. `removed` is of no
/// use here.
pub fn find_to_erase(source: &mut dyn Source) -> Result<Found> {
    search(source, None)
}

fn search(source: &mut dyn Source, key: Option<Key>) -> Result<Found> {
    let len = source.len();
    let mut plan = Plan {
        source,
        key,
        patches: Vec::new(),
        ranges: Vec::new(),
        tables: Vec::new(),
        samples: Vec::new(),
        read: 0,
        scanned: 0,
        block: (0, Vec::new()),
        steps: 0,
    };
    let done = match plan.file(len) {
        Ok(()) => plan.finish(),
        Err(stop) => Err(stop),
    };
    match done {
        Ok(found) => Ok(found),
        Err(Stop::Unknown) => Ok(Found {
            edits: Edits::default(),
            removed: Removed::default(),
            is_clean: false,
        }),
        Err(Stop::Io(error)) => Err(error),
    }
}

impl Edits {
    pub fn is_empty(&self) -> bool {
        self.patches.is_empty() && self.covers.is_empty()
    }

    /// Changes a piece of the file that starts at `offset`.
    pub fn apply(&self, offset: u64, bytes: &mut [u8]) -> Result<()> {
        let piece = Span::new(offset, offset + bytes.len() as u64);
        let first = self.covers.partition_point(|span| span.end <= offset);
        let covers = self.covers.iter().skip(first);
        for span in covers.take_while(|span| span.start < piece.end) {
            let part = Span::new(span.start.max(offset), span.end.min(piece.end));
            let bytes = slice(bytes, offset, part)?;
            match &self.key {
                Some(key) => hide(key, part.start, bytes)?,
                None => bytes.fill(0),
            }
        }
        for patch in self.patches.iter().filter(|p| p.span().overlaps(piece)) {
            let part = Span::new(patch.offset.max(offset), patch.span().end.min(piece.end));
            let from = usize::try_from(part.start - patch.offset).map_err(|_| invalid())?;
            let new = patch.bytes.get(from..).unwrap_or_default();
            for (byte, new) in slice(bytes, offset, part)?.iter_mut().zip(new) {
                *byte = *new;
            }
        }
        Ok(())
    }
}

impl Removed {
    pub fn is_empty(&self) -> bool {
        self.patches.is_empty() && self.ranges.is_empty()
    }

    /// The edits that turn the changed file in `source` back into the original. Everything
    /// here was stored for a long time, so nothing about it is taken for granted.
    pub fn restore(&self, source: &mut dyn Source) -> Result<Edits> {
        let len = source.len();
        let bytes: usize = self.patches.iter().map(|patch| patch.bytes.len()).sum();
        let patches: Vec<Span> = self.patches.iter().map(Patch::span).collect();
        let is_small = self.patches.len() <= MAX_PATCHES
            && bytes <= MAX_PATCH_BYTES
            && self.ranges.len() <= MAX_RANGES
            && self.tables.len() <= MAX_TABLES;
        let is_inside = |table: &Table| self.ranges.iter().any(|range| range.contains(table.span));
        if !is_small
            || !is_ordered(&patches, len)
            || !is_ordered(&self.ranges, len)
            || !self.tables.iter().all(is_inside)
            || (!self.ranges.is_empty() && self.key.is_none())
        {
            return Err(invalid());
        }
        let mut edits = Edits {
            patches: self.patches.clone(),
            covers: self.ranges.clone(),
            key: self.key.clone(),
        };
        if !self.tables.is_empty() {
            let mut revealed = Revealed {
                source,
                edits: &edits,
            };
            let mut samples = Vec::new();
            for table in &self.tables {
                samples.extend(movie::hidden_samples(&mut revealed, *table)?);
            }
            edits.covers = join(&self.ranges, samples);
        }
        if !is_ordered(&edits.covers, len) || collides(&patches, &edits.covers) {
            return Err(invalid());
        }
        Ok(edits)
    }
}

struct Revealed<'a> {
    source: &'a mut dyn Source,
    edits: &'a Edits,
}

impl Source for Revealed<'_> {
    fn len(&self) -> u64 {
        self.source.len()
    }

    fn read_at(&mut self, offset: u64, buffer: &mut [u8]) -> Result<()> {
        self.source.read_at(offset, buffer)?;
        self.edits.apply(offset, buffer)
    }
}

fn invalid() -> Error {
    ErrorKind::InvalidData.into()
}

fn slice(bytes: &mut [u8], offset: u64, part: Span) -> Result<&mut [u8]> {
    let index = |at: u64| usize::try_from(at - offset).map_err(|_| invalid());
    let (from, to) = (index(part.start)?, index(part.end)?);
    bytes.get_mut(from..to).ok_or_else(invalid)
}

/// The position in the file is the position in the key stream. It ends at 256 GiB, the
/// cipher refuses anything beyond that.
fn hide(key: &Key, offset: u64, bytes: &mut [u8]) -> Result<()> {
    let mut stream = ChaCha20::new(&(*key.expose()).into(), &[0; 12].into());
    stream.try_seek(offset).map_err(|_| invalid())?;
    stream.try_apply_keystream(bytes).map_err(|_| invalid())
}

fn is_ordered(spans: &[Span], len: u64) -> bool {
    spans.iter().all(|span| !span.is_empty() && span.end <= len)
        && spans
            .windows(2)
            .all(|pair| matches!(pair, [a, b] if a.end <= b.start))
}

/// Both in order.
fn collides(a: &[Span], b: &[Span]) -> bool {
    let (mut a, mut b) = (a.iter().peekable(), b.iter().peekable());
    while let (Some(x), Some(y)) = (a.peek(), b.peek()) {
        if x.overlaps(**y) {
            return true;
        }
        if x.end <= y.start {
            a.next();
        } else {
            b.next();
        }
    }
    false
}

fn join(ranges: &[Span], more: Vec<Span>) -> Vec<Span> {
    let mut all = ranges.to_vec();
    all.extend(more);
    merge(all)
}

/// Sorted, and what touches becomes one.
fn merge(mut spans: Vec<Span>) -> Vec<Span> {
    spans.retain(|span| !span.is_empty());
    spans.sort_unstable();
    let mut merged: Vec<Span> = Vec::with_capacity(spans.len());
    for span in spans {
        match merged.last_mut() {
            Some(last) if span.start <= last.end => last.end = last.end.max(span.end),
            _ => merged.push(span),
        }
    }
    merged
}

/// What is left of `whole` without `parts`.
fn gaps(whole: Span, parts: Vec<Span>) -> Vec<Span> {
    let mut gaps = Vec::new();
    let mut at = whole.start;
    for part in merge(parts) {
        if part.start > at {
            gaps.push(Span::new(at, part.start.min(whole.end)));
        }
        at = at.max(part.end);
        if at >= whole.end {
            break;
        }
    }
    gaps.push(Span::new(at, whole.end));
    gaps.retain(|gap| !gap.is_empty());
    gaps
}

enum Stop {
    Io(Error),
    /// Not a structure that is understood completely.
    Unknown,
}

impl From<Error> for Stop {
    fn from(error: Error) -> Self {
        Self::Io(error)
    }
}

type Parsed<T> = std::result::Result<T, Stop>;

struct Plan<'a> {
    source: &'a mut dyn Source,
    key: Option<Key>,
    patches: Vec<Patch>,
    ranges: Vec<Span>,
    tables: Vec<Table>,
    samples: Vec<Span>,
    read: u64,
    /// Compressed data, counted apart from `read`.
    scanned: u64,
    /// The last block `next_marker` has read, and where it starts.
    block: (u64, Vec<u8>),
    steps: u64,
}

/// To go back when a part turns out to be something else.
struct Mark([usize; 4]);

impl Plan<'_> {
    fn file(&mut self, len: u64) -> Parsed<()> {
        let head = self.read(0, len.min(16))?;
        let whole = Span::new(0, len);
        match head.as_slice() {
            [0xFF, 0xD8, 0xFF, ..] => self.jpeg_with_trailer(whole),
            [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, ..] => self.png(whole),
            [b'G', b'I', b'F', b'8', b'7' | b'9', b'a', ..] => self.gif(whole),
            [
                b'R',
                b'I',
                b'F',
                b'F',
                _,
                _,
                _,
                _,
                b'W',
                b'E',
                b'B',
                b'P',
                ..,
            ] => self.webp(whole),
            [b'I', b'I', 42, 0, ..] | [b'M', b'M', 0, 42, ..] => self.tiff_file(whole),
            [_, _, _, _, kind @ ..] if movie::is_start(kind) => {
                let end = self.boxes(whole, 0)?;
                self.hide(Span::new(end, len))
            }
            _ => Err(Stop::Unknown),
        }
    }

    fn mark(&self) -> Mark {
        Mark([
            self.patches.len(),
            self.ranges.len(),
            self.tables.len(),
            self.samples.len(),
        ])
    }

    fn undo(&mut self, Mark([patches, ranges, tables, samples]): Mark) {
        self.patches.truncate(patches);
        self.ranges.truncate(ranges);
        self.tables.truncate(tables);
        self.samples.truncate(samples);
    }

    fn step(&mut self) -> Parsed<()> {
        self.steps += 1;
        if self.steps > MAX_STEPS {
            return Err(Stop::Unknown);
        }
        Ok(())
    }

    fn read(&mut self, at: u64, len: u64) -> Parsed<Vec<u8>> {
        let is_inside = at
            .checked_add(len)
            .is_some_and(|end| end <= self.source.len());
        self.read += len;
        self.step()?;
        if !is_inside || len > MAX_BLOCK || self.read > MAX_READ {
            return Err(Stop::Unknown);
        }
        let mut bytes = vec![0; usize::try_from(len).map_err(|_| Stop::Unknown)?];
        self.source.read_at(at, &mut bytes)?;
        Ok(bytes)
    }

    fn array<const N: usize>(&mut self, at: u64) -> Parsed<[u8; N]> {
        self.read(at, N as u64)?
            .try_into()
            .map_err(|_| Stop::Unknown)
    }

    fn patch(&mut self, offset: u64, bytes: Vec<u8>) -> Parsed<()> {
        if bytes.len() <= MAX_PATCH_BYTES && self.read(offset, bytes.len() as u64)? == bytes {
            return Ok(());
        }
        if bytes.len() > MAX_PATCH_BYTES || self.patches.len() > 4 * MAX_PATCHES {
            return Err(Stop::Unknown);
        }
        self.patches.push(Patch { offset, bytes });
        Ok(())
    }

    fn hide(&mut self, span: Span) -> Parsed<()> {
        if span.is_empty() {
            return Ok(());
        }
        // Padding tells nothing, and leaving it out keeps the list short.
        let mut at = span.start;
        while self
            .read(at, (span.end - at).min(1 << 16))?
            .iter()
            .all(|byte| *byte == 0)
        {
            at = (at + (1 << 16)).min(span.end);
            if at == span.end {
                return Ok(());
            }
        }
        if self.ranges.len() > 8 * MAX_RANGES {
            return Err(Stop::Unknown);
        }
        self.ranges.push(span);
        Ok(())
    }

    /// The bytes as they will be, for checksums.
    fn result(&mut self, span: Span) -> Parsed<Vec<u8>> {
        let mut bytes = self.read(span.start, span.len())?;
        self.edits()?.apply(span.start, &mut bytes)?;
        Ok(bytes)
    }

    /// A patch inside a hidden part is no longer needed.
    fn edits(&self) -> Parsed<Edits> {
        let covers = join(&self.ranges, self.samples.clone());
        let is_hidden = |span: Span| {
            let at = covers.partition_point(|cover| cover.end <= span.start);
            covers.get(at).is_some_and(|cover| cover.contains(span))
        };
        let mut patches: Vec<Patch> = self
            .patches
            .iter()
            .filter(|patch| !is_hidden(patch.span()))
            .cloned()
            .collect();
        patches.sort_by_key(|patch| patch.offset);
        patches.dedup();
        let spans: Vec<Span> = patches.iter().map(Patch::span).collect();
        if !is_ordered(&spans, self.source.len()) || collides(&spans, &covers) {
            return Err(Stop::Unknown);
        }
        Ok(Edits {
            patches,
            covers,
            key: self.key.clone(),
        })
    }

    fn finish(mut self) -> Parsed<Found> {
        let mut edits = self.edits()?;
        let ranges = merge(std::mem::take(&mut self.ranges));
        let bytes: usize = edits.patches.iter().map(|patch| patch.bytes.len()).sum();
        // The key stream ends there.
        let is_too_long = edits.covers.last().is_some_and(|span| span.end > 256 << 30);
        if edits.patches.len() > MAX_PATCHES
            || bytes > MAX_PATCH_BYTES
            || ranges.len() > MAX_RANGES
            || self.tables.len() > MAX_TABLES
            || is_too_long
        {
            return Err(Stop::Unknown);
        }
        let mut originals = Vec::with_capacity(edits.patches.len());
        for patch in &edits.patches {
            let bytes = self.read(patch.offset, patch.bytes.len() as u64)?;
            let offset = patch.offset;
            originals.push(Patch { offset, bytes });
        }
        if edits.covers.is_empty() {
            edits.key = None;
        }
        Ok(Found {
            removed: Removed {
                patches: originals,
                ranges,
                tables: self.tables,
                key: edits.key.clone(),
            },
            edits,
            is_clean: true,
        })
    }
}

#[cfg(test)]
mod tests;
