//! A short form for storing. Numbers have 7 bits per byte, the lowest first. Positions count
//! from the end of the part before, so the parts are in order by construction.

use super::{Edits, Patch, Removed, Span, Table};
use crate::Key;

const VERSION: u8 = 1;

#[derive(Default)]
struct Writer(Vec<u8>);

impl Writer {
    fn number(&mut self, mut number: u64) {
        while number > 0x7F {
            self.0.push((number & 0x7F) as u8 | 0x80);
            number >>= 7;
        }
        self.0.push(number as u8);
    }

    fn spans(&mut self, spans: &[Span]) {
        self.number(spans.len() as u64);
        let mut end = 0;
        for span in spans {
            self.number(span.start.saturating_sub(end));
            self.number(span.len());
            end = span.end;
        }
    }

    fn patches(&mut self, patches: &[Patch]) {
        self.spans(&patches.iter().map(Patch::span).collect::<Vec<_>>());
        patches.iter().for_each(|patch| self.0.extend(&patch.bytes));
    }

    fn key(&mut self, key: Option<&Key>) {
        self.0.push(u8::from(key.is_some()));
        self.0.extend(key.iter().flat_map(|key| key.expose()));
    }
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn bytes(&mut self, len: u64) -> Option<&'a [u8]> {
        let (bytes, rest) = self.0.split_at_checked(usize::try_from(len).ok()?)?;
        self.0 = rest;
        Some(bytes)
    }

    fn number(&mut self) -> Option<u64> {
        let mut number = 0;
        for shift in (0..63).step_by(7) {
            let [byte] = *self.bytes(1)? else { return None };
            number |= u64::from(byte & 0x7F) << shift;
            if byte & 0x80 == 0 {
                return Some(number);
            }
        }
        None
    }

    fn count(&mut self) -> Option<u64> {
        // Everything that is counted needs at least two bytes.
        self.number()
            .filter(|count| *count <= self.0.len() as u64 / 2)
    }

    fn spans(&mut self) -> Option<Vec<Span>> {
        let mut end: u64 = 0;
        (0..self.count()?)
            .map(|_| {
                let start = end.checked_add(self.number()?)?;
                end = start.checked_add(self.number()?)?;
                Some(Span::new(start, end))
            })
            .collect()
    }

    fn patches(&mut self) -> Option<Vec<Patch>> {
        self.spans()?
            .into_iter()
            .map(|span| {
                Some(Patch {
                    offset: span.start,
                    bytes: self.bytes(span.len())?.to_vec(),
                })
            })
            .collect()
    }

    fn key(&mut self) -> Option<Option<Key>> {
        match self.bytes(1)? {
            [0] => Some(None),
            [1] => Some(Some(Key::from_slice(self.bytes(32)?).ok()?)),
            _ => None,
        }
    }
}

impl Removed {
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Writer(vec![VERSION]);
        out.key(self.key.as_ref());
        out.patches(&self.patches);
        out.spans(&self.ranges);
        out.number(self.tables.len() as u64);
        for table in &self.tables {
            out.number(table.base);
            out.number(table.span.start);
            out.number(table.span.len());
        }
        out.0
    }

    /// What it says about a file is checked in `restore`.
    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        let mut bytes = Reader(bytes);
        if bytes.bytes(1)? != [VERSION] {
            return None;
        }
        let removed = Self {
            key: bytes.key()?,
            patches: bytes.patches()?,
            ranges: bytes.spans()?,
            tables: (0..bytes.count()?)
                .map(|_| {
                    let (base, start) = (bytes.number()?, bytes.number()?);
                    let end = start.checked_add(bytes.number()?)?;
                    let span = Span::new(start, end);
                    Some(Table { base, span })
                })
                .collect::<Option<_>>()?,
        };
        bytes.0.is_empty().then_some(removed)
    }
}

impl Edits {
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Writer(vec![VERSION]);
        out.key(self.key.as_ref());
        out.patches(&self.patches);
        out.spans(&self.covers);
        out.0
    }

    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        let mut bytes = Reader(bytes);
        if bytes.bytes(1)? != [VERSION] {
            return None;
        }
        let edits = Self {
            key: bytes.key()?,
            patches: bytes.patches()?,
            covers: bytes.spans()?,
        };
        bytes.0.is_empty().then_some(edits)
    }
}
