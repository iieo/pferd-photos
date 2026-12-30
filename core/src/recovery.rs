use bip39::{Language, Mnemonic};
use zeroize::Zeroizing;

use crate::{Error, Key, Result, kdf};

/// 256 random bits shown as 24 English words. The last word contains a checksum.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecoveryKey(Key);

impl RecoveryKey {
    pub fn generate() -> Result<Self> {
        Key::generate().map(Self)
    }

    pub(crate) const fn from_key(key: Key) -> Self {
        Self(key)
    }

    pub(crate) const fn key(&self) -> &Key {
        &self.0
    }

    pub fn to_words(&self) -> Result<Zeroizing<String>> {
        let words = Mnemonic::from_entropy_in(Language::English, self.0.expose())
            .map_err(|_| Error::RecoveryKey)?;
        Ok(Zeroizing::new(words.words().collect::<Vec<_>>().join(" ")))
    }

    /// Accepts any capitalisation and spacing.
    pub fn from_words(words: &str) -> Result<Self> {
        let lower = Zeroizing::new(words.to_lowercase());
        let normalized = Zeroizing::new(lower.split_whitespace().collect::<Vec<_>>().join(" "));
        let mnemonic = Mnemonic::parse_in_normalized(Language::English, &normalized)
            .map_err(|_| Error::RecoveryKey)?;
        let entropy = Zeroizing::new(mnemonic.to_entropy());
        Key::from_slice(&entropy)
            .map(Self)
            .map_err(|_| Error::RecoveryKey)
    }

    pub(crate) fn wrapping(&self) -> Result<Key> {
        kdf::derive(self.0.expose(), &[], "recovery/wrapping", &[])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_round_trip() {
        let key = RecoveryKey::generate().unwrap();
        let words = key.to_words().unwrap();
        assert_eq!(words.split(' ').count(), 24);
        assert!(RecoveryKey::from_words(&words).unwrap() == key);
        let messy = format!("  {}\n", words.to_uppercase().replace(' ', "  \n"));
        assert!(RecoveryKey::from_words(&messy).unwrap() == key);
    }

    #[test]
    fn rejects_typos_and_short_phrases() {
        let zeros = "abandon ".repeat(23);
        assert!(RecoveryKey::from_words(&format!("{zeros}art")).is_ok());
        assert!(RecoveryKey::from_words(&format!("{zeros}abandon")).is_err());
        assert!(RecoveryKey::from_words(&format!("{zeros}pferd")).is_err());
        // Valid 12-word phrase, but only 128 bits.
        let short = format!("{}about", "abandon ".repeat(11));
        assert!(RecoveryKey::from_words(&short).is_err());
    }
}
