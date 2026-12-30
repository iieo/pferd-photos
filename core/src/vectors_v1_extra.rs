//! Values added after `v1.json`. The same rule applies: never update, only add.

use std::{fs, path::Path};

use serde_json::{Value, json};

use crate::{
    AccountId, Context, Identity, Key, Purpose, StorageRecord, Unlocked, seal_key,
    sealed::seal_with_salt,
};

const PATH: &str = "tests/vectors/v1-extra.json";

fn unlocked() -> (Unlocked, StorageRecord) {
    let account_id = AccountId([9; 16]);
    let context = Context::new([&account_id.0]);
    let master = Key::from_bytes([10; 32]);
    let seed = Key::from_bytes([6; 32]);
    let recovery = Key::from_bytes([4; 32]);
    let seal = |purpose, key: &Key| seal_key(&master, purpose, &context, key).unwrap();
    let record = StorageRecord {
        account_id,
        master_key_by_recovery: Vec::new(),
        recovery_key_by_master: seal(Purpose::RecoveryKeyByMaster, &recovery),
        identity_by_master: seal(Purpose::IdentityByMaster, &seed),
        public_identity: Identity::from_seed(&seed).unwrap().public(),
    };
    let unlocked = Unlocked::with_master_key(&record, master.clone()).unwrap();
    (unlocked, record)
}

fn fixed() -> Value {
    let key = Key::from_bytes([1; 32]);
    let context = Context::new([b"album", b"file"]);
    let sealed =
        |purpose| hex::encode(seal_with_salt(&key, purpose, &context, b"hello", &[2; 32]).unwrap());
    let (unlocked, _) = unlocked();
    json!({
        "sealed_file_private": sealed(Purpose::FilePrivate),
        "sealed_record": sealed(Purpose::Record),
        "sealed_album_record": sealed(Purpose::AlbumRecord),
        "sealed_link_secret": sealed(Purpose::LinkSecret),
        "sealed_link_label": sealed(Purpose::LinkLabel),
        "records_key": hex::encode(unlocked.records_key().unwrap().expose()),
        "links_key": hex::encode(unlocked.links_key().unwrap().expose()),
        "record_id": hex::encode(
            unlocked.record_id(&Context::new([b"favorite", &[11; 16]])).unwrap()
        ),
        "album_member_tag": hex::encode(
            unlocked.album_member_tag(&[12; 16], &AccountId([13; 16])).unwrap()
        ),
        "tv_code": unlocked.identity().public().tv_code(),
    })
}

#[test]
fn added_formats_have_not_changed() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(PATH);
    let (owner, record) = unlocked();
    let recipient = Identity::from_seed(&Key::from_bytes([7; 32])).unwrap();
    if !path.exists() {
        let mut all = fixed();
        let shared = owner
            .share_recovery_key(&record, &recipient.public())
            .unwrap();
        all["shared_recovery_key"] = hex::encode(shared).into();
        let tv = recipient
            .public()
            .seal_tv_key(&[12; 16], &Key::from_bytes([8; 32]))
            .unwrap();
        all["sealed_tv_key"] = hex::encode(tv).into();
        fs::write(&path, serde_json::to_string_pretty(&all).unwrap() + "\n").unwrap();
        panic!("created {PATH}, run the test again");
    }
    let mut stored: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    let mut take = |name: &str| {
        let value = stored.as_object_mut().unwrap().remove(name).unwrap();
        hex::decode(value.as_str().unwrap()).unwrap()
    };
    let (shared, tv) = (take("shared_recovery_key"), take("sealed_tv_key"));
    let recovery = recipient
        .open_recovery_key(&owner.identity().public(), &owner.account_id(), &shared)
        .unwrap();
    assert_eq!(recovery.key().expose(), &[4; 32]);
    let album_key = recipient.open_tv_key(&[12; 16], &tv).unwrap();
    assert_eq!(album_key.expose(), &[8; 32]);
    assert_eq!(fixed(), stored);
}
