use zeroize::Zeroizing;

use crate::{Context, KdfParams, Key, Purpose, Result, SALT_LEN, kdf, password, sealed};

/// The random part of a shared link. It stands behind the `#`, which browsers do not send
/// to the server.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LinkSecret(Key);

impl LinkSecret {
    pub fn generate() -> Result<Self> {
        Key::generate().map(Self)
    }

    pub fn from_slice(bytes: &[u8]) -> Result<Self> {
        Key::from_slice(bytes).map(Self)
    }

    pub const fn expose(&self) -> &[u8; 32] {
        self.0.expose()
    }

    pub fn unlock(&self) -> Result<LinkKeys> {
        LinkKeys::derive(self.expose(), "link")
    }

    /// The password is part of the key. The full link alone cannot decrypt anything.
    pub fn unlock_with_password(
        &self,
        password: &str,
        salt: &[u8; SALT_LEN],
        params: KdfParams,
    ) -> Result<LinkKeys> {
        let stretched = password::stretch(password, salt, params)?;
        let combined = Zeroizing::new([*self.expose(), *stretched.expose()].concat());
        LinkKeys::derive(&combined, "link-with-password")
    }

    pub fn new_password_salt() -> Result<[u8; SALT_LEN]> {
        password::new_salt()
    }
}

#[derive(Debug)]
pub struct LinkKeys {
    /// Shown to the server before it hands out files, so that it can limit attempts.
    pub access: Key,
    wrapping: Key,
}

impl LinkKeys {
    fn derive(ikm: &[u8], label: &str) -> Result<Self> {
        Ok(Self {
            access: kdf::derive(ikm, &[], &format!("{label}/access"), &[])?,
            wrapping: kdf::derive(ikm, &[], &format!("{label}/wrapping"), &[])?,
        })
    }

    pub fn seal_album_key(&self, link_id: &[u8], album_key: &Key) -> Result<Vec<u8>> {
        let context = Context::new([link_id]);
        sealed::seal_key(&self.wrapping, Purpose::AlbumKeyInLink, &context, album_key)
    }

    pub fn open_album_key(&self, link_id: &[u8], sealed: &[u8]) -> Result<Key> {
        let context = Context::new([link_id]);
        sealed::open_key(&self.wrapping, Purpose::AlbumKeyInLink, &context, sealed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn password_is_required_for_decryption() {
        let secret = LinkSecret::generate().unwrap();
        let salt = LinkSecret::new_password_salt().unwrap();
        let with = |password: &str| {
            secret
                .unlock_with_password(password, &salt, KdfParams::LINK)
                .unwrap()
        };
        let album_key = Key::generate().unwrap();
        let sealed = with("Hochzeit").seal_album_key(b"id", &album_key).unwrap();
        assert!(with("Hochzeit").open_album_key(b"id", &sealed).unwrap() == album_key);
        assert!(with("hochzeit").open_album_key(b"id", &sealed).is_err());
        assert!(
            secret
                .unlock()
                .unwrap()
                .open_album_key(b"id", &sealed)
                .is_err()
        );
        assert!(with("Hochzeit").open_album_key(b"other", &sealed).is_err());
    }

    #[test]
    fn works_without_password() {
        let secret = LinkSecret::generate().unwrap();
        let album_key = Key::generate().unwrap();
        let keys = secret.unlock().unwrap();
        let sealed = keys.seal_album_key(b"id", &album_key).unwrap();
        let received = LinkSecret::from_slice(secret.expose()).unwrap();
        let opened = received.unlock().unwrap().open_album_key(b"id", &sealed);
        assert!(opened.unwrap() == album_key);
        assert!(keys.access != keys.wrapping);
    }
}
