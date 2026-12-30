//! Pins the byte formats. If this test fails, existing libraries can no longer be read:
//! add a new format version instead of updating the file.

use std::{fs, path::Path};

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    App, ChunkSize, ContentHasher, Context, Identity, KdfParams, Key, Kind, LinkSecret,
    PasswordKeys, Purpose, RecoveryKey, decrypt, open, sealed::seal_with_salt,
    stream::StreamWriter,
};

const PATH: &str = "tests/vectors/v1.json";

fn plaintext(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i % 251) as u8).collect()
}

fn stream(len: usize) -> Vec<u8> {
    let key = Key::from_bytes([1; 32]);
    let chunk = ChunkSize::from_log2(12).unwrap();
    let (mut writer, header) =
        StreamWriter::with_salt(&key, App::Photos, Kind::Original, chunk, &[2; 32]).unwrap();
    let mut out = header.to_vec();
    let data = plaintext(len);
    let mut chunks = data.chunks(chunk.bytes()).peekable();
    while let Some(chunk) = chunks.next() {
        out.extend(writer.write(chunk, chunks.peek().is_none()).unwrap());
    }
    out
}

fn fixed() -> Value {
    let key = Key::from_bytes([1; 32]);
    let context = Context::new([b"album", b"file"]);
    let sealed = seal_with_salt(&key, Purpose::Metadata, &context, b"hello", &[2; 32]).unwrap();
    let password = PasswordKeys::derive("Grün 123", &[3; 16], KdfParams::LINK).unwrap();
    let recovery = RecoveryKey::from_key(Key::from_bytes([4; 32]));
    let secret = LinkSecret::from_slice(&[5; 32]).unwrap();
    let link = secret.unlock().unwrap();
    let link_password = secret
        .unlock_with_password("Grün 123", &[3; 16], KdfParams::LINK)
        .unwrap();
    let mut hasher = ContentHasher::new(&key).unwrap();
    hasher.update(b"hello");
    let public = Identity::from_seed(&Key::from_bytes([6; 32]))
        .unwrap()
        .public();
    json!({
        "sealed_metadata": hex::encode(sealed),
        "stream_5_bytes": hex::encode(stream(5)),
        "stream_9000_bytes_sha256": hex::encode(Sha256::digest(stream(9000))),
        "password_login": hex::encode(password.login.expose()),
        "password_wrapping": hex::encode(password.wrapping.expose()),
        "recovery_words": *recovery.to_words().unwrap(),
        "recovery_wrapping": hex::encode(recovery.wrapping().unwrap().expose()),
        "link_access": hex::encode(link.access.expose()),
        "link_password_access": hex::encode(link_password.access.expose()),
        "content_id": hex::encode(hasher.finish().as_bytes()),
        "public_identity": hex::encode(public.to_bytes()),
    })
}

#[test]
fn formats_have_not_changed() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(PATH);
    let sender = Identity::from_seed(&Key::from_bytes([6; 32])).unwrap();
    let recipient = Identity::from_seed(&Key::from_bytes([7; 32])).unwrap();
    let album_key = Key::from_bytes([8; 32]);

    if !path.exists() {
        // Encapsulation is randomised, so this one is created once and only opened afterwards.
        let shared = sender
            .share_album_key(&recipient.public(), b"album", &album_key)
            .unwrap();
        let mut all = fixed();
        all["shared_album_key"] = hex::encode(shared).into();
        fs::write(&path, serde_json::to_string_pretty(&all).unwrap() + "\n").unwrap();
        panic!("created {PATH}, run the test again");
    }

    let mut stored: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    let shared = stored
        .as_object_mut()
        .unwrap()
        .remove("shared_album_key")
        .unwrap();
    let shared = hex::decode(shared.as_str().unwrap()).unwrap();
    let opened = recipient.open_album_key(&sender.public(), b"album", &shared);
    assert!(opened.unwrap() == album_key);

    let key = Key::from_bytes([1; 32]);
    let bytes = |name: &str| hex::decode(stored[name].as_str().unwrap()).unwrap();
    let context = Context::new([b"album", b"file"]);
    let metadata = open(&key, Purpose::Metadata, &context, &bytes("sealed_metadata")).unwrap();
    assert_eq!(metadata.as_slice(), b"hello");
    let file = decrypt(&key, App::Photos, Kind::Original, &bytes("stream_5_bytes")).unwrap();
    assert_eq!(file.as_slice(), plaintext(5));

    assert_eq!(fixed(), stored);
}
