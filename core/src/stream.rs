use std::{
    io::{Read, Write},
    ops::{Range, RangeInclusive},
};

use chacha20poly1305::{
    Key as CipherKey, KeyInit, XChaCha20Poly1305, XNonce,
    aead::{Aead, Payload},
};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

use crate::{ContentHasher, Error, Key, Result, kdf, secret};

const MAGIC: [u8; 4] = *b"E2PH";
const VERSION: u8 = 1;
const PREFIX_LEN: usize = 8;
const SALT_LEN: usize = 32;
const COMMITMENT_LEN: usize = 32;
const LABEL: &str = "stream";

pub const HEADER_LEN: usize = PREFIX_LEN + SALT_LEN + COMMITMENT_LEN;
pub const TAG_LEN: usize = 16;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum App {
    Photos = 1,
    Locker = 2,
}

/// What the file is. The server cannot pass off a thumbnail as the original.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Kind {
    Original = 1,
    Thumbnail = 2,
    Preview = 3,
    VideoPreview = 4,
    Sidecar = 5,
}

/// Chunk size as a power of two, from 4 KiB to 16 MiB.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChunkSize(u8);

impl ChunkSize {
    const LOG2: RangeInclusive<u8> = 12..=24;

    pub const SMALL: Self = Self(16);
    /// 256 KiB: small enough to seek quickly in a video, with 0.006 % overhead.
    pub const LARGE: Self = Self(18);

    pub fn from_log2(log2: u8) -> Result<Self> {
        if Self::LOG2.contains(&log2) {
            Ok(Self(log2))
        } else {
            Err(Error::Malformed)
        }
    }

    pub const fn bytes(self) -> usize {
        1 << self.0
    }
}

/// Whether the plaintext length is already known from authenticated metadata.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Length {
    Trusted(u64),
    /// Only safe if every chunk is read. A shortened file then fails at its last chunk,
    /// but reading just the beginning would not notice.
    Unverified,
}

struct Cipher(XChaCha20Poly1305);

impl Cipher {
    fn new(key: &Key) -> Self {
        Self(XChaCha20Poly1305::new(&CipherKey::from(*key.expose())))
    }

    /// Index and end marker are in the nonce, so chunks cannot be reordered, dropped or
    /// appended. The key is unique per file, so nonces never repeat.
    fn nonce(index: u64, last: bool) -> XNonce {
        let mut nonce = [0; 24];
        for (to, from) in nonce.iter_mut().zip(index.to_be_bytes()) {
            *to = from;
        }
        if let Some(end) = nonce.last_mut() {
            *end = u8::from(last);
        }
        XNonce::from(nonce)
    }

    fn encrypt(&self, index: u64, last: bool, plaintext: &[u8]) -> Result<Vec<u8>> {
        self.0
            .encrypt(&Self::nonce(index, last), Payload::from(plaintext))
            .map_err(|_| Error::State)
    }

    fn decrypt(&self, index: u64, last: bool, ciphertext: &[u8]) -> Result<Vec<u8>> {
        self.0
            .decrypt(&Self::nonce(index, last), Payload::from(ciphertext))
            .map_err(|_| Error::Decrypt)
    }
}

pub struct StreamWriter {
    cipher: Cipher,
    chunk: usize,
    index: u64,
    finished: bool,
}

impl StreamWriter {
    /// Returns the writer and the header that goes in front of the first chunk.
    pub fn new(
        file_key: &Key,
        app: App,
        kind: Kind,
        chunk: ChunkSize,
    ) -> Result<(Self, [u8; HEADER_LEN])> {
        Self::with_salt(file_key, app, kind, chunk, &secret::random()?)
    }

    pub(crate) fn with_salt(
        file_key: &Key,
        app: App,
        kind: Kind,
        chunk: ChunkSize,
        salt: &[u8; SALT_LEN],
    ) -> Result<(Self, [u8; HEADER_LEN])> {
        let [m0, m1, m2, m3] = MAGIC;
        let prefix: [u8; PREFIX_LEN] = [m0, m1, m2, m3, VERSION, app as u8, kind as u8, chunk.0];
        let (key, commitment) = kdf::derive_committed(file_key, salt, LABEL, &prefix)?;
        let header = [prefix.as_slice(), salt, &commitment]
            .concat()
            .try_into()
            .map_err(|_| Error::State)?;
        let writer = Self {
            cipher: Cipher::new(&key),
            chunk: chunk.bytes(),
            index: 0,
            finished: false,
        };
        Ok((writer, header))
    }

    /// Continues an interrupted file at chunk `index`. The caller must never encrypt a chunk
    /// again whose ciphertext may have left the device: with the same key and a changed
    /// source that would reveal the difference between both versions.
    pub fn resume(
        file_key: &Key,
        app: App,
        kind: Kind,
        header: &[u8; HEADER_LEN],
        index: u64,
    ) -> Result<Self> {
        let (key, chunk) = parse_header(file_key, app, kind, header)?;
        Ok(Self {
            cipher: Cipher::new(&key),
            chunk: chunk.bytes(),
            index,
            finished: false,
        })
    }

    pub const fn chunk_len(&self) -> usize {
        self.chunk
    }

    /// Every chunk but the last must be exactly `chunk_len` long. Only an empty file may
    /// end with an empty chunk.
    pub fn write(&mut self, plaintext: &[u8], last: bool) -> Result<Vec<u8>> {
        let valid = if last {
            plaintext.len() <= self.chunk && (!plaintext.is_empty() || self.index == 0)
        } else {
            plaintext.len() == self.chunk
        };
        if self.finished || !valid {
            return Err(Error::State);
        }
        let ciphertext = self.cipher.encrypt(self.index, last, plaintext)?;
        self.index = self.index.checked_add(1).ok_or(Error::State)?;
        self.finished = last;
        Ok(ciphertext)
    }
}

/// Decrypts chunks in any order, which is what makes seeking in videos possible.
pub struct StreamReader {
    cipher: Cipher,
    chunk: u64,
    chunks: u64,
    plaintext_len: u64,
}

impl StreamReader {
    /// `stored_len` is the size of the encrypted file including its header.
    pub fn open(
        file_key: &Key,
        app: App,
        kind: Kind,
        header: &[u8; HEADER_LEN],
        stored_len: u64,
        length: Length,
    ) -> Result<Self> {
        let (key, chunk) = parse_header(file_key, app, kind, header)?;
        let chunk = chunk.bytes() as u64;

        let tag = TAG_LEN as u64;
        let body = stored_len
            .checked_sub(HEADER_LEN as u64)
            .filter(|body| *body >= tag)
            .ok_or(Error::Malformed)?;
        let chunks = body.div_ceil(chunk + tag);
        let plaintext_len = chunks
            .checked_mul(tag)
            .and_then(|tags| body.checked_sub(tags))
            .ok_or(Error::Malformed)?;
        // A trailing chunk without content is never written.
        if chunks > 1 && plaintext_len <= (chunks - 1) * chunk {
            return Err(Error::Malformed);
        }
        if let Length::Trusted(expected) = length
            && expected != plaintext_len
        {
            return Err(Error::Decrypt);
        }
        Ok(Self {
            cipher: Cipher::new(&key),
            chunk,
            chunks,
            plaintext_len,
        })
    }

    pub const fn chunk_count(&self) -> u64 {
        self.chunks
    }

    pub const fn plaintext_len(&self) -> u64 {
        self.plaintext_len
    }

    /// Where chunk `index` is in the stored file, for an HTTP range request.
    pub fn stored_range(&self, index: u64) -> Result<Range<u64>> {
        let plain = self.plaintext_range(index)?;
        let start = HEADER_LEN as u64 + plain.start + index * TAG_LEN as u64;
        Ok(start..start + (plain.end - plain.start) + TAG_LEN as u64)
    }

    /// Which part of the original file chunk `index` holds.
    pub fn plaintext_range(&self, index: u64) -> Result<Range<u64>> {
        if index >= self.chunks {
            return Err(Error::State);
        }
        let start = index * self.chunk;
        Ok(start..(start + self.chunk).min(self.plaintext_len))
    }

    /// The chunks needed to read `range` of the original file.
    pub fn chunks_for(&self, range: Range<u64>) -> Result<Range<u64>> {
        if range.start >= range.end || range.end > self.plaintext_len {
            return Err(Error::State);
        }
        Ok(range.start / self.chunk..range.end.div_ceil(self.chunk))
    }

    pub fn read(&self, index: u64, ciphertext: &[u8]) -> Result<Vec<u8>> {
        let range = self.stored_range(index)?;
        if ciphertext.len() as u64 != range.end - range.start {
            return Err(Error::Malformed);
        }
        self.cipher
            .decrypt(index, index + 1 == self.chunks, ciphertext)
    }
}

fn parse_header(
    file_key: &Key,
    app: App,
    kind: Kind,
    header: &[u8; HEADER_LEN],
) -> Result<(Key, ChunkSize)> {
    let (prefix, rest) = header.split_at(PREFIX_LEN);
    let (salt, stored_commitment) = rest.split_at(SALT_LEN);
    let &[m0, m1, m2, m3, version, stored_app, stored_kind, log2] = prefix else {
        return Err(Error::Malformed);
    };
    if [m0, m1, m2, m3] != MAGIC {
        return Err(Error::Malformed);
    }
    if version != VERSION {
        return Err(Error::UnsupportedVersion);
    }
    if stored_app != app as u8 || stored_kind != kind as u8 {
        return Err(Error::Malformed);
    }
    let chunk = ChunkSize::from_log2(log2)?;
    let (key, commitment) = kdf::derive_committed(file_key, salt, LABEL, prefix)?;
    if !bool::from(commitment.as_slice().ct_eq(stored_commitment)) {
        return Err(Error::Decrypt);
    }
    Ok((key, chunk))
}

/// Size of the encrypted file for a given plaintext length.
pub fn stored_len(plaintext_len: u64, chunk: ChunkSize) -> Result<u64> {
    let chunks = plaintext_len.div_ceil(chunk.bytes() as u64).max(1);
    chunks
        .checked_mul(TAG_LEN as u64)
        .and_then(|tags| tags.checked_add(plaintext_len))
        .and_then(|body| body.checked_add(HEADER_LEN as u64))
        .ok_or(Error::State)
}

/// Encrypts a whole file and returns its plaintext length. `hasher` sees the plaintext, so
/// a file is read only once for upload and duplicate detection.
pub fn encrypt_from(
    file_key: &Key,
    app: App,
    kind: Kind,
    chunk: ChunkSize,
    mut input: impl Read,
    mut output: impl Write,
    mut hasher: Option<&mut ContentHasher>,
) -> Result<u64> {
    let (mut writer, header) = StreamWriter::new(file_key, app, kind, chunk)?;
    output.write_all(&header)?;
    let mut current = Zeroizing::new(Vec::with_capacity(chunk.bytes()));
    let mut next = Zeroizing::new(Vec::with_capacity(chunk.bytes()));
    fill(&mut input, &mut current, chunk.bytes())?;
    let mut total = 0_u64;
    loop {
        // One chunk ahead, because the last one has to be marked.
        fill(&mut input, &mut next, chunk.bytes())?;
        let last = next.is_empty();
        if let Some(hasher) = hasher.as_mut() {
            hasher.update(&current);
        }
        total = total
            .checked_add(current.len() as u64)
            .ok_or(Error::State)?;
        output.write_all(&writer.write(&current, last)?)?;
        if last {
            output.flush()?;
            return Ok(total);
        }
        std::mem::swap(&mut current, &mut next);
    }
}

/// Decrypts a whole file. On error the output is incomplete and must be thrown away.
pub fn decrypt_from(
    file_key: &Key,
    app: App,
    kind: Kind,
    mut input: impl Read,
    stored_len: u64,
    length: Length,
    mut output: impl Write,
) -> Result<u64> {
    let mut header = [0; HEADER_LEN];
    input.read_exact(&mut header)?;
    let reader = StreamReader::open(file_key, app, kind, &header, stored_len, length)?;
    let mut buffer = Vec::new();
    for index in 0..reader.chunk_count() {
        let range = reader.stored_range(index)?;
        let len = usize::try_from(range.end - range.start).map_err(|_| Error::Malformed)?;
        fill(&mut input, &mut buffer, len)?;
        output.write_all(&Zeroizing::new(reader.read(index, &buffer)?))?;
    }
    output.flush()?;
    Ok(reader.plaintext_len())
}

pub fn encrypt(
    file_key: &Key,
    app: App,
    kind: Kind,
    chunk: ChunkSize,
    plaintext: &[u8],
) -> Result<Vec<u8>> {
    let mut output = Vec::new();
    encrypt_from(file_key, app, kind, chunk, plaintext, &mut output, None)?;
    Ok(output)
}

pub fn decrypt(file_key: &Key, app: App, kind: Kind, stored: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let mut output = Zeroizing::new(Vec::with_capacity(stored.len()));
    if stored.len() < HEADER_LEN {
        return Err(Error::Malformed);
    }
    decrypt_from(
        file_key,
        app,
        kind,
        stored,
        stored.len() as u64,
        Length::Unverified,
        &mut *output,
    )?;
    Ok(output)
}

fn fill(input: &mut impl Read, buffer: &mut Vec<u8>, len: usize) -> Result<()> {
    buffer.clear();
    input.take(len as u64).read_to_end(buffer)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use proptest::prelude::*;

    use super::*;

    const CHUNK: ChunkSize = ChunkSize(12);
    const FULL: usize = 4096 + TAG_LEN;

    fn key() -> Key {
        Key::from_bytes([9; 32])
    }

    fn sample(len: usize) -> Vec<u8> {
        (0..len).map(|i| (i % 251) as u8).collect()
    }

    fn enc(plaintext: &[u8]) -> Vec<u8> {
        encrypt(&key(), App::Photos, Kind::Original, CHUNK, plaintext).unwrap()
    }

    fn dec(stored: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        decrypt(&key(), App::Photos, Kind::Original, stored)
    }

    fn reader(stored: &[u8], length: Length) -> Result<StreamReader> {
        let header = stored[..HEADER_LEN].try_into().unwrap();
        let len = stored.len() as u64;
        StreamReader::open(&key(), App::Photos, Kind::Original, header, len, length)
    }

    #[test]
    fn round_trip_around_chunk_borders() {
        for len in [0, 1, 4095, 4096, 4097, 8191, 8192, 8193, 20_000] {
            let plaintext = sample(len);
            let stored = enc(&plaintext);
            let chunks = len.div_ceil(4096).max(1);
            assert_eq!(stored.len(), HEADER_LEN + len + chunks * TAG_LEN);
            assert_eq!(stored_len(len as u64, CHUNK).unwrap(), stored.len() as u64);
            assert_eq!(dec(&stored).unwrap().as_slice(), plaintext);
        }
    }

    #[test]
    fn rejects_truncation_at_every_length() {
        let stored = enc(&sample(9000));
        for len in 0..stored.len() {
            assert!(dec(&stored[..len]).is_err(), "accepted {len} bytes");
        }
    }

    #[test]
    fn trusted_length_catches_truncation_before_reading() {
        let stored = enc(&sample(9000));
        assert!(reader(&stored, Length::Trusted(9000)).is_ok());
        let cut = &stored[..HEADER_LEN + FULL];
        assert!(reader(cut, Length::Trusted(9000)).is_err());
    }

    #[test]
    fn rejects_swapped_repeated_and_appended_chunks() {
        let stored = enc(&sample(3 * 4096));
        let (header, body) = stored.split_at(HEADER_LEN);
        let chunks: Vec<_> = body.chunks(FULL).collect();
        let build = |order: &[usize]| {
            let mut file = header.to_vec();
            order
                .iter()
                .for_each(|i| file.extend_from_slice(chunks[*i]));
            file
        };
        assert!(dec(&build(&[0, 1, 2])).is_ok());
        for order in [&[1, 0, 2][..], &[0, 2], &[0, 1], &[0, 1, 1], &[0, 1, 2, 2]] {
            assert!(dec(&build(order)).is_err(), "accepted {order:?}");
        }
        let mut longer = stored.clone();
        longer.extend_from_slice(&[0; TAG_LEN]);
        assert!(dec(&longer).is_err());
    }

    #[test]
    fn rejects_other_key_app_and_kind() {
        let stored = enc(b"photo");
        let other = Key::from_bytes([8; 32]);
        assert!(decrypt(&other, App::Photos, Kind::Original, &stored).is_err());
        assert!(decrypt(&key(), App::Locker, Kind::Original, &stored).is_err());
        assert!(decrypt(&key(), App::Photos, Kind::Thumbnail, &stored).is_err());
        // Relabelling the header does not help.
        let mut relabelled = stored.clone();
        relabelled[6] = Kind::Thumbnail as u8;
        assert!(decrypt(&key(), App::Photos, Kind::Thumbnail, &relabelled).is_err());
    }

    #[test]
    fn rejects_every_flipped_bit() {
        let stored = enc(b"photo");
        for i in 0..stored.len() {
            for bit in 0..8 {
                let mut bad = stored.clone();
                bad[i] ^= 1 << bit;
                assert!(dec(&bad).is_err(), "accepted flip in byte {i}");
            }
        }
    }

    #[test]
    fn survives_absurd_sizes() {
        let stored = enc(b"photo");
        let header = stored[..HEADER_LEN].try_into().unwrap();
        for len in [0, 71, 72, 87, u64::MAX - 1, u64::MAX] {
            let _ = StreamReader::open(
                &key(),
                App::Photos,
                Kind::Original,
                header,
                len,
                Length::Unverified,
            )
            .map(|r| r.stored_range(r.chunk_count() - 1));
        }
    }

    #[test]
    fn resumes_in_the_middle() {
        let plaintext = sample(3 * 4096 - 5);
        let (mut writer, header) =
            StreamWriter::new(&key(), App::Photos, Kind::Original, CHUNK).unwrap();
        let chunks: Vec<_> = plaintext.chunks(4096).collect();
        let mut stored = header.to_vec();
        stored.extend(writer.write(chunks[0], false).unwrap());
        let resume = |kind| StreamWriter::resume(&key(), App::Photos, kind, &header, 1);
        assert!(resume(Kind::Preview).is_err());
        let mut writer = resume(Kind::Original).unwrap();
        stored.extend(writer.write(chunks[1], false).unwrap());
        stored.extend(writer.write(chunks[2], true).unwrap());
        assert_eq!(dec(&stored).unwrap().as_slice(), plaintext);
    }

    #[test]
    fn writer_enforces_the_chunk_rules() {
        let new = || {
            StreamWriter::new(&key(), App::Photos, Kind::Original, CHUNK)
                .unwrap()
                .0
        };
        assert!(new().write(&[0; 10], false).is_err());
        assert!(new().write(&[0; 4097], true).is_err());
        let mut writer = new();
        writer.write(&[0; 4096], false).unwrap();
        assert!(writer.write(&[], true).is_err());
        writer.write(&[1], true).unwrap();
        assert!(writer.write(&[1], true).is_err());
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(128))]

        #[test]
        fn any_range_can_be_read_on_its_own(
            len in 1_usize..30_000,
            a in any::<prop::sample::Index>(),
            b in any::<prop::sample::Index>(),
        ) {
            let plaintext = sample(len);
            let stored = enc(&plaintext);
            let reader = reader(&stored, Length::Trusted(len as u64)).unwrap();
            let (a, b) = (a.index(len), b.index(len));
            let (start, end) = (a.min(b), a.max(b) + 1);
            let chunks = reader.chunks_for(start as u64..end as u64).unwrap();
            let offset = reader.plaintext_range(chunks.start).unwrap().start as usize;
            let mut out = Vec::new();
            for index in chunks {
                let range = reader.stored_range(index).unwrap();
                let bytes = &stored[range.start as usize..range.end as usize];
                out.extend(reader.read(index, bytes).unwrap());
            }
            prop_assert_eq!(&out[start - offset..end - offset], &plaintext[start..end]);
        }

        #[test]
        fn garbage_never_panics(bytes in prop::collection::vec(any::<u8>(), 0..300)) {
            prop_assert!(dec(&bytes).is_err());
            let mut with_header = enc(b"")[..HEADER_LEN].to_vec();
            with_header.extend(&bytes);
            prop_assert!(dec(&with_header).is_err());
        }
    }
}
