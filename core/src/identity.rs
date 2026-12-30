use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use sha2::{Digest, Sha256};
use x_wing::{
    CIPHERTEXT_SIZE, Ciphertext, DecapsulationKeyRejectNonContrib, Decapsulator,
    ENCAPSULATION_KEY_SIZE, Encapsulate, EncapsulationKey, KeyExport, TryDecapsulate,
};
use zeroize::Zeroizing;

use crate::{AccountId, Context, Error, Key, Purpose, RecoveryKey, Result, kdf, sealed};

pub const ENCAPSULATION_KEY_LEN: usize = ENCAPSULATION_KEY_SIZE;
pub const VERIFYING_KEY_LEN: usize = 32;
pub const SIGNATURE_LEN: usize = 64;

const VERSION: u8 = 1;
const SHARE_LABEL: &[u8] = b"e2ee-photos/v1/share-signature\0";
const ALBUM_LABEL: &[u8] = b"e2ee-photos/v1/album-share-signature\0";
const FINGERPRINT_LABEL: &[u8] = b"e2ee-photos/v1/identity-fingerprint\0";
const EPOCH_LEN: usize = 8;
const CONTACT_LABEL: &[u8] = b"e2ee-photos/v1/trusted-contact-signature\0";
const TV_LABEL: &[u8] = b"e2ee-photos/v1/tv-code\0";
const PROOF_LABEL: &[u8] = b"e2ee-photos/v1/recovery-proof\0";
const CODE_LABEL: &[u8] = b"e2ee-photos/v1/safety-code\0";

/// An album key encrypted for one person and signed by the sender.
pub type SharedKey = Vec<u8>;

/// The key pairs of an account: X-Wing (X25519 with ML-KEM-768) to receive album keys,
/// Ed25519 to sign them.
pub struct Identity {
    decapsulation: DecapsulationKeyRejectNonContrib,
    signing: SigningKey,
}

#[derive(Clone, PartialEq, Eq)]
pub struct PublicIdentity {
    encapsulation: EncapsulationKey,
    verifying: VerifyingKey,
}

impl std::fmt::Debug for PublicIdentity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PublicIdentity(..)")
    }
}

impl Identity {
    /// A throwaway identity, for a television. The caller keeps the seed as long as the
    /// session lasts.
    pub fn ephemeral(seed: &Key) -> Result<Self> {
        Self::from_seed(seed)
    }

    /// Both key pairs come from one stored seed.
    pub(crate) fn from_seed(seed: &Key) -> Result<Self> {
        let decapsulation = kdf::derive(seed.expose(), &[], "identity/x-wing", &[])?;
        let signing = kdf::derive(seed.expose(), &[], "identity/ed25519", &[])?;
        Ok(Self {
            decapsulation: DecapsulationKeyRejectNonContrib::from(*decapsulation.expose()),
            signing: SigningKey::from_bytes(signing.expose()),
        })
    }

    pub fn public(&self) -> PublicIdentity {
        PublicIdentity {
            encapsulation: self.decapsulation.encapsulation_key().clone(),
            verifying: self.signing.verifying_key(),
        }
    }

    /// `album_id` is signed too, so the server cannot attach the key to another album.
    pub fn share_album_key(
        &self,
        recipient: &PublicIdentity,
        album_id: &[u8],
        album_key: &Key,
    ) -> Result<SharedKey> {
        let context = share_context(b"album", &self.public(), recipient, album_id);
        self.share_key(
            recipient,
            &context,
            SHARE_LABEL,
            Purpose::AlbumKey,
            album_key,
        )
    }

    /// Like `share_album_key`, with the number of the key signed along. The recipient can tell
    /// that a key is older than one it already had, whatever the server says.
    pub fn share_album_key_at(
        &self,
        recipient: &PublicIdentity,
        album_id: &[u8],
        epoch: u64,
        album_key: &Key,
    ) -> Result<SharedKey> {
        let context = epoch_context(&self.public(), recipient, album_id, epoch);
        let purpose = Purpose::AlbumKey;
        let shared = self.share_key(recipient, &context, ALBUM_LABEL, purpose, album_key)?;
        Ok([epoch.to_be_bytes().as_slice(), &shared].concat())
    }

    /// `sender` as in `open_album_key`.
    pub fn open_album_key_at(
        &self,
        sender: &PublicIdentity,
        album_id: &[u8],
        shared: &[u8],
    ) -> Result<(Key, u64)> {
        let (epoch, shared) = shared
            .split_first_chunk::<EPOCH_LEN>()
            .ok_or(Error::Malformed)?;
        let epoch = u64::from_be_bytes(*epoch);
        let context = epoch_context(sender, &self.public(), album_id, epoch);
        let purpose = Purpose::AlbumKey;
        self.open_shared(sender, &context, ALBUM_LABEL, purpose, shared)
            .map(|key| (key, epoch))
    }

    pub(crate) fn share_recovery_key(
        &self,
        contact: &PublicIdentity,
        account_id: &[u8],
        recovery: &Key,
    ) -> Result<Vec<u8>> {
        let context = share_context(b"trusted", &self.public(), contact, account_id);
        let purpose = Purpose::RecoveryKeyForContact;
        self.share_key(contact, &context, CONTACT_LABEL, purpose, recovery)
    }

    /// `owner` must be the identity this device already knows, as in `open_album_key`.
    pub fn open_recovery_key(
        &self,
        owner: &PublicIdentity,
        account_id: &AccountId,
        shared: &[u8],
    ) -> Result<RecoveryKey> {
        let context = share_context(b"trusted", owner, &self.public(), &account_id.0);
        let purpose = Purpose::RecoveryKeyForContact;
        self.open_shared(owner, &context, CONTACT_LABEL, purpose, shared)
            .map(RecoveryKey::from_key)
    }

    fn share_key(
        &self,
        recipient: &PublicIdentity,
        context: &Context,
        label: &[u8],
        purpose: Purpose,
        key: &Key,
    ) -> Result<Vec<u8>> {
        let sealed = seal_to(recipient, context, purpose, key)?;
        let signature = self.signing.sign(&share_message(label, context, &sealed));
        Ok([signature.to_bytes().as_slice(), &sealed].concat())
    }

    /// `sender` must be the identity this device already knows for that person, not one the
    /// server just supplied along with the key.
    pub fn open_album_key(
        &self,
        sender: &PublicIdentity,
        album_id: &[u8],
        shared: &[u8],
    ) -> Result<Key> {
        let context = share_context(b"album", sender, &self.public(), album_id);
        self.open_shared(sender, &context, SHARE_LABEL, Purpose::AlbumKey, shared)
    }

    fn open_shared(
        &self,
        sender: &PublicIdentity,
        context: &Context,
        label: &[u8],
        purpose: Purpose,
        shared: &[u8],
    ) -> Result<Key> {
        let (signature, sealed) = shared
            .split_first_chunk::<SIGNATURE_LEN>()
            .ok_or(Error::Malformed)?;
        sender
            .verifying
            .verify_strict(
                &share_message(label, context, sealed),
                &Signature::from_bytes(signature),
            )
            .map_err(|_| Error::Signature)?;
        self.open_sealed(context, purpose, sealed)
    }

    /// Opens a file key from a guest upload. It is anonymous: it says nothing about who sent it.
    pub fn open_guest_key(&self, link_id: &[u8], sealed: &[u8]) -> Result<Key> {
        self.open_sealed(&guest_context(link_id), Purpose::AlbumKey, sealed)
    }

    /// For a television that shows one album. It cannot tell who sent the key.
    pub fn open_tv_key(&self, album_id: &[u8], sealed: &[u8]) -> Result<Key> {
        self.open_sealed(&tv_context(album_id), Purpose::AlbumKeyForTv, sealed)
    }

    /// Proves to a server that lost its database that this account belongs to the caller.
    /// `challenge` is chosen by the server and `server` names it, so a proof cannot be
    /// replayed elsewhere.
    pub fn prove_recovery(&self, server: &str, challenge: &[u8; 32]) -> [u8; SIGNATURE_LEN] {
        self.signing
            .sign(&proof_message(server, challenge))
            .to_bytes()
    }

    fn open_sealed(&self, context: &Context, purpose: Purpose, sealed: &[u8]) -> Result<Key> {
        let (&version, rest) = sealed.split_first().ok_or(Error::Malformed)?;
        if version != VERSION {
            return Err(Error::UnsupportedVersion);
        }
        let (ciphertext, boxed) = rest
            .split_at_checked(CIPHERTEXT_SIZE)
            .ok_or(Error::Malformed)?;
        let encapsulated = Ciphertext::try_from(ciphertext).map_err(|_| Error::Malformed)?;
        let shared = Zeroizing::new(
            self.decapsulation
                .try_decapsulate(&encapsulated)
                .map_err(|_| Error::Decrypt)?,
        );
        let key = kdf::derive(&shared[..], ciphertext, "share/key", context.as_bytes())?;
        sealed::open_key(&key, purpose, context, boxed)
    }
}

impl PublicIdentity {
    pub fn to_bytes(&self) -> Vec<u8> {
        [
            self.encapsulation.to_bytes().as_slice(),
            self.verifying.as_bytes(),
        ]
        .concat()
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let (encapsulation, verifying) = bytes
            .split_at_checked(ENCAPSULATION_KEY_LEN)
            .ok_or(Error::Malformed)?;
        let verifying = verifying.try_into().map_err(|_| Error::Malformed)?;
        let verifying = VerifyingKey::from_bytes(verifying).map_err(|_| Error::Malformed)?;
        if verifying.is_weak() {
            return Err(Error::Malformed);
        }
        Ok(Self {
            encapsulation: EncapsulationKey::try_from(encapsulation)
                .map_err(|_| Error::Malformed)?,
            verifying,
        })
    }

    /// Stands for this identity where the whole one would take too much room.
    pub fn fingerprint(&self) -> [u8; 32] {
        Sha256::new()
            .chain_update(FINGERPRINT_LABEL)
            .chain_update(self.to_bytes())
            .finalize()
            .into()
    }

    pub fn seal_guest_key(&self, link_id: &[u8], file_key: &Key) -> Result<Vec<u8>> {
        seal_to(self, &guest_context(link_id), Purpose::AlbumKey, file_key)
    }

    pub fn seal_tv_key(&self, album_id: &[u8], album_key: &Key) -> Result<Vec<u8>> {
        let purpose = Purpose::AlbumKeyForTv;
        seal_to(self, &tv_context(album_id), purpose, album_key)
    }

    /// 20 digits shown on the television and in the app. If they match, the server has not
    /// put its own key in place of the television's.
    pub fn tv_code(&self) -> String {
        let bytes = self.to_bytes();
        digits::<4>(|block| {
            Sha256::new()
                .chain_update(TV_LABEL)
                .chain_update([block])
                .chain_update(&bytes)
        })
    }

    pub fn verify_recovery(
        &self,
        server: &str,
        challenge: &[u8; 32],
        proof: &[u8; SIGNATURE_LEN],
    ) -> Result<()> {
        self.verifying
            .verify_strict(
                &proof_message(server, challenge),
                &Signature::from_bytes(proof),
            )
            .map_err(|_| Error::Signature)
    }

    /// 60 digits in groups of 5, the same on both phones. If they match, the server has not
    /// swapped anyone's keys.
    pub fn safety_code(&self, other: &Self) -> String {
        let (mut a, mut b) = (self.to_bytes(), other.to_bytes());
        if a > b {
            std::mem::swap(&mut a, &mut b);
        }
        digits::<12>(|block| {
            Sha256::new()
                .chain_update(CODE_LABEL)
                .chain_update([block])
                .chain_update(&a)
                .chain_update(&b)
        })
    }
}

fn digits<const BLOCKS: u8>(hash: impl Fn(u8) -> Sha256) -> String {
    let mut code = String::new();
    for block in 0..BLOCKS {
        let number = hash(block)
            .finalize()
            .iter()
            .take(8)
            .fold(0_u64, |acc, byte| acc << 8 | u64::from(*byte));
        if block > 0 {
            code.push(' ');
        }
        code.push_str(&format!("{:05}", number % 100_000));
    }
    code
}

fn seal_to(
    recipient: &PublicIdentity,
    context: &Context,
    purpose: Purpose,
    key: &Key,
) -> Result<Vec<u8>> {
    // The library panics without randomness, so check for it first.
    crate::secret::random::<1>()?;
    let (ciphertext, shared) = recipient.encapsulation.encapsulate();
    let shared = Zeroizing::new(shared);
    let wrapping = kdf::derive(&shared[..], &ciphertext, "share/key", context.as_bytes())?;
    let boxed = sealed::seal_key(&wrapping, purpose, context, key)?;
    Ok([&[VERSION], ciphertext.as_slice(), &boxed].concat())
}

fn share_context(
    kind: &[u8],
    sender: &PublicIdentity,
    recipient: &PublicIdentity,
    id: &[u8],
) -> Context {
    Context::new([kind, &sender.to_bytes(), &recipient.to_bytes(), id])
}

fn epoch_context(
    sender: &PublicIdentity,
    recipient: &PublicIdentity,
    album_id: &[u8],
    epoch: u64,
) -> Context {
    let (sender, recipient) = (sender.to_bytes(), recipient.to_bytes());
    let epoch = epoch.to_be_bytes();
    Context::new([b"album-epoch", &sender, &recipient, album_id, &epoch])
}

/// Recognises an album key without revealing it.
pub fn album_key_digest(album_id: &[u8], album_key: &Key) -> Result<[u8; 16]> {
    let digest = kdf::derive(album_key.expose(), &[], "album-key/digest", album_id)?;
    digest
        .expose()
        .first_chunk()
        .copied()
        .ok_or(Error::Malformed)
}

fn tv_context(album_id: &[u8]) -> Context {
    Context::new([b"tv", album_id])
}

fn guest_context(link_id: &[u8]) -> Context {
    Context::new([b"guest", link_id])
}

fn share_message(label: &[u8], context: &Context, sealed: &[u8]) -> Vec<u8> {
    [label, context.as_bytes(), sealed].concat()
}

fn proof_message(server: &str, challenge: &[u8; 32]) -> Vec<u8> {
    [
        PROOF_LABEL,
        Context::new([server.as_bytes(), challenge]).as_bytes(),
    ]
    .concat()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn identity(seed: u8) -> Identity {
        Identity::from_seed(&Key::from_bytes([seed; 32])).unwrap()
    }

    #[test]
    fn shares_an_album_key() {
        let (anna, ben, eve) = (identity(1), identity(2), identity(3));
        let album_key = Key::generate().unwrap();
        let shared = anna
            .share_album_key(&ben.public(), b"album", &album_key)
            .unwrap();
        let open = |who: &Identity, from: &Identity, album: &[u8]| {
            who.open_album_key(&from.public(), album, &shared)
        };
        assert!(open(&ben, &anna, b"album").unwrap() == album_key);
        assert!(open(&eve, &anna, b"album").is_err());
        assert!(open(&ben, &eve, b"album").is_err());
        assert!(open(&ben, &anna, b"other").is_err());
        for i in (0..shared.len()).step_by(7) {
            let mut bad = shared.clone();
            bad[i] ^= 1;
            assert!(ben.open_album_key(&anna.public(), b"album", &bad).is_err());
        }
    }

    #[test]
    fn the_number_of_an_album_key_is_signed() {
        let (anna, ben) = (identity(1), identity(2));
        let key = Key::generate().unwrap();
        let shared = anna
            .share_album_key_at(&ben.public(), b"album", 7, &key)
            .unwrap();
        let open = |shared: &[u8]| ben.open_album_key_at(&anna.public(), b"album", shared);
        assert!(open(&shared).unwrap() == (key.clone(), 7));
        for i in (0..shared.len()).step_by(7).chain([7]) {
            let mut bad = shared.clone();
            bad[i] ^= 1;
            assert!(open(&bad).is_err());
        }
        assert!(
            ben.open_album_key(&anna.public(), b"album", &shared[8..])
                .is_err()
        );
        assert_ne!(
            album_key_digest(b"a", &key).unwrap(),
            album_key_digest(b"b", &key).unwrap()
        );
        assert_ne!(anna.public().fingerprint(), ben.public().fingerprint());
    }

    #[test]
    fn guest_keys_belong_to_one_link() {
        let owner = identity(1);
        let file_key = Key::generate().unwrap();
        let sealed = owner.public().seal_guest_key(b"link", &file_key).unwrap();
        assert!(owner.open_guest_key(b"link", &sealed).unwrap() == file_key);
        assert!(owner.open_guest_key(b"other", &sealed).is_err());
        assert!(identity(2).open_guest_key(b"link", &sealed).is_err());
    }

    #[test]
    fn recovery_proof_is_bound_to_server_and_challenge() {
        let anna = identity(1);
        let proof = anna.prove_recovery("photos.example", &[1; 32]);
        let verify = |who: &Identity, server: &str, challenge: u8| {
            who.public()
                .verify_recovery(server, &[challenge; 32], &proof)
        };
        assert!(verify(&anna, "photos.example", 1).is_ok());
        assert!(verify(&anna, "evil.example", 1).is_err());
        assert!(verify(&anna, "photos.example", 2).is_err());
        assert!(verify(&identity(2), "photos.example", 1).is_err());
    }

    #[test]
    fn a_television_opens_only_its_album() {
        let seed = Key::generate().unwrap();
        let tv = Identity::ephemeral(&seed).unwrap();
        let album_key = Key::generate().unwrap();
        let sealed = tv.public().seal_tv_key(b"album", &album_key).unwrap();
        assert!(tv.open_tv_key(b"album", &sealed).unwrap() == album_key);
        assert!(tv.open_tv_key(b"other", &sealed).is_err());
        assert!(tv.open_guest_key(b"album", &sealed).is_err());
        assert!(identity(1).open_tv_key(b"album", &sealed).is_err());
        assert_eq!(tv.public().tv_code().len(), 23);
        assert_ne!(tv.public().tv_code(), identity(1).public().tv_code());
    }

    #[test]
    fn public_identity_round_trip() {
        let public = identity(1).public();
        let bytes = public.to_bytes();
        assert_eq!(bytes.len(), ENCAPSULATION_KEY_LEN + VERIFYING_KEY_LEN);
        assert!(PublicIdentity::from_bytes(&bytes).unwrap() == public);
        assert!(PublicIdentity::from_bytes(&bytes[1..]).is_err());
        let mut weak = bytes;
        weak[ENCAPSULATION_KEY_LEN..].fill(0);
        assert!(PublicIdentity::from_bytes(&weak).is_err());
    }

    #[test]
    fn safety_code_is_symmetric() {
        let (anna, ben) = (identity(1).public(), identity(2).public());
        let code = anna.safety_code(&ben);
        assert_eq!(code, ben.safety_code(&anna));
        assert_eq!(code.len(), 71);
        assert_ne!(code, anna.safety_code(&identity(3).public()));
    }
}
