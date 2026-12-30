use hmac::{Hmac, KeyInit, Mac};
use sha2::Sha256;

use crate::{Error, Key, Result};

/// Identifies exact duplicates within one account. Keyed, so the server cannot test
/// whether someone owns a known file.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ContentId([u8; 32]);

impl ContentId {
    pub const fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

pub struct ContentHasher(Hmac<Sha256>);

impl ContentHasher {
    pub fn new(key: &Key) -> Result<Self> {
        Hmac::new_from_slice(key.expose())
            .map(Self)
            .map_err(|_| Error::State)
    }

    pub fn update(&mut self, bytes: &[u8]) {
        self.0.update(bytes);
    }

    pub fn finish(self) -> ContentId {
        ContentId(self.0.finalize().into_bytes().into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn depends_on_content_and_key_but_not_on_chunking() {
        let id = |key: u8, parts: &[&[u8]]| {
            let mut hasher = ContentHasher::new(&Key::from_bytes([key; 32])).unwrap();
            parts.iter().for_each(|part| hasher.update(part));
            hasher.finish()
        };
        assert_eq!(id(1, &[b"photo"]), id(1, &[b"ph", b"oto"]));
        assert_ne!(id(1, &[b"photo"]), id(1, &[b"photos"]));
        assert_ne!(id(1, &[b"photo"]), id(2, &[b"photo"]));
    }
}
