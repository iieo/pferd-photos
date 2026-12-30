//! Signed key numbers and the owner's album state. Never update, only add.

use std::{fs, path::Path};

use serde_json::{Value, json};

use crate::{Context, Identity, Key, Purpose, album_key_digest, sealed::seal_with_salt};

const PATH: &str = "tests/vectors/v1-state.json";

fn fixed() -> Value {
    let key = Key::from_bytes([1; 32]);
    let context = Context::new([&[9; 16], &[12; 16]]);
    let sender = Identity::from_seed(&Key::from_bytes([6; 32])).unwrap();
    let sealed = seal_with_salt(&key, Purpose::AlbumState, &context, b"hello", &[2; 32]);
    json!({
        "sealed_album_state": hex::encode(sealed.unwrap()),
        "album_key_digest": hex::encode(album_key_digest(&[12; 16], &key).unwrap()),
        "identity_fingerprint": hex::encode(sender.public().fingerprint()),
    })
}

#[test]
fn state_formats_have_not_changed() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(PATH);
    let sender = Identity::from_seed(&Key::from_bytes([6; 32])).unwrap();
    let recipient = Identity::from_seed(&Key::from_bytes([7; 32])).unwrap();
    if !path.exists() {
        let mut all = fixed();
        let key = Key::from_bytes([8; 32]);
        let shared = sender.share_album_key_at(&recipient.public(), &[12; 16], 3, &key);
        all["shared_album_key"] = hex::encode(shared.unwrap()).into();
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
    let (key, epoch) = recipient
        .open_album_key_at(&sender.public(), &[12; 16], &shared)
        .unwrap();
    assert_eq!((key.expose(), epoch), (&[8; 32], 3));
    assert_eq!(fixed(), stored);
}
