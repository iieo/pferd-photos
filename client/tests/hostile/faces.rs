//! Faces and people on two devices that do not know about each other's changes.

use std::collections::HashSet;

use super::*;

fn found(x: f64) -> DetectedFace {
    DetectedFace {
        area: FaceBox {
            x,
            y: 0.1,
            width: 0.1,
            height: 0.1,
        },
        score: 0.9,
        embedding: vec![0.5, -0.25],
    }
}

/// Photos with two faces each, the first at 0.1 and the second at 0.5.
async fn photos(setup: &Setup, names: &[&str]) -> Vec<String> {
    let session = &setup.session;
    accept_uploads(setup, |_| None);
    session.set_face_search(true).unwrap();
    let mut files = Vec::new();
    for name in names {
        let file = queue(setup, name).await;
        session.run_uploads(None).await.unwrap();
        session
            .save_faces(&file, "m1", &[found(0.1), found(0.5)])
            .unwrap();
        files.push(file);
    }
    files
}

fn faces(session: &Session, file: &str) -> Vec<Face> {
    let mut faces = session.faces_in_file(file).unwrap();
    faces.sort_by(|a, b| a.area.x.total_cmp(&b.area.x));
    faces
}

fn first(session: &Session, file: &str) -> FaceRef {
    refer(&faces(session, file)[0])
}

fn refer(face: &Face) -> FaceRef {
    FaceRef {
        file_id: face.file_id.clone(),
        face_id: face.id.clone(),
    }
}

fn group(session: &Session, faces: &[FaceRef]) -> String {
    let grouping = FaceGrouping {
        person_id: None,
        faces: faces.to_vec(),
    };
    let ids = session.group_faces(&[grouping]).unwrap();
    ids[0].clone().unwrap()
}

fn join(session: &Session, person: &str, faces: &[FaceRef]) -> Option<String> {
    let grouping = FaceGrouping {
        person_id: Some(person.to_owned()),
        faces: faces.to_vec(),
    };
    session.group_faces(&[grouping]).unwrap().remove(0)
}

fn edit(session: &Session, face: &FaceRef, change: FaceChange) -> FaceUndo {
    let face = face.clone();
    session.change_faces(&[FaceEdit { face, change }]).unwrap()
}

fn assign(person: &str) -> FaceChange {
    let person_id = person.to_owned();
    FaceChange::Assign { person_id }
}

fn reject(person: &str) -> FaceChange {
    let person_id = person.to_owned();
    FaceChange::Reject { person_id }
}

fn group_of(session: &Session, face: &FaceRef) -> Option<String> {
    let all = session.all_faces().unwrap();
    all.into_iter()
        .find(|known| refer(known) == *face)
        .and_then(|known| known.person_id)
}

fn answer(group: &str, left_out: &[FaceRef], action: FaceAction) -> FaceAnswer {
    FaceAnswer {
        group_id: group.to_owned(),
        left_out: left_out.to_vec(),
        action,
    }
}

fn person(session: &Session, id: &str) -> Option<Person> {
    let people = session.people().unwrap();
    people.into_iter().find(|person| person.id == id)
}

/// Everything a person can see about faces.
fn state(session: &Session) -> (Vec<Person>, Vec<Face>) {
    (session.people().unwrap(), session.all_faces().unwrap())
}

/// Hands the newest records from one device to the other.
async fn pass_on(setup: &Setup, from: &Session, to: &Session, cursor: &str) {
    from.sync().await.unwrap();
    setup.mock.0.lock().unwrap().pages.clear();
    let mut records = saved_records(&setup.mock);
    for record in &mut records {
        record["revision"] = i64::from(cursor.as_bytes()[0]).into();
    }
    setup.mock.page(&records, cursor, false, false);
    to.sync().await.unwrap();
}

/// The same library on a second device.
async fn second(setup: &Setup, files: &[String]) -> Session {
    let device = new_device(setup);
    setup.session.sync().await.unwrap();
    let mut changes = saved_records(&setup.mock);
    changes.extend(files.iter().map(|id| served(setup, id, json!({}))));
    setup.mock.page(&changes, "0", false, false);
    device.sync().await.unwrap();
    assert_eq!(state(&device), state(&setup.session));
    device
}

#[tokio::test]
async fn a_rejection_survives_what_another_device_does() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a"]).await;
    let face = first(phone, &files[0]);
    let anna = phone.create_person(Some("Anna")).unwrap();
    edit(phone, &face, assign(&anna));
    let tablet = second(&setup, &files).await;

    // The tablet says no while the phone scans again and finds out about it later.
    edit(&tablet, &face, reject(&anna));
    phone
        .save_faces(&files[0], "m1", &[found(0.1), found(0.5)])
        .unwrap();
    phone.set_person_ignored(&anna, false).unwrap();
    pass_on(&setup, &tablet, phone, "1").await;
    let now = &faces(phone, &files[0])[0];
    assert_eq!((&now.person_id, now.by_user), (&None, false));
    assert_eq!(now.rejected_person_ids, std::slice::from_ref(&anna));
    // The grouping does not put it back.
    assert_eq!(join(phone, &anna, std::slice::from_ref(&face)), None);
    pass_on(&setup, phone, &tablet, "2").await;
    assert_eq!(state(&tablet), state(phone));

    // Only a person can.
    edit(phone, &face, assign(&anna));
    pass_on(&setup, phone, &tablet, "3").await;
    let now = &faces(&tablet, &files[0])[0];
    assert_eq!(now.person_id.as_ref(), Some(&anna));
    assert!(now.by_user && now.rejected_person_ids.is_empty());
}

#[tokio::test]
async fn a_bad_face_keeps_its_photo_and_a_no_keeps_the_group() {
    let setup = setup().await;
    let session = &setup.session;
    let files = photos(&setup, &["a", "b"]).await;
    let both = [first(session, &files[0]), first(session, &files[1])];
    let anna = session.create_person(Some("Anna")).unwrap();
    let ben = session.create_person(Some("Ben")).unwrap();
    let id = group(session, &both);
    let photos_of = |id: &str| {
        let person_id = id.to_owned();
        let scope = TimelineScope::Person { person_id };
        session.timeline(&scope).unwrap().count()
    };
    edit(session, &both[0], FaceChange::SetBad { is_bad: true });
    let shown = person(session, &id).unwrap();
    assert_eq!((shown.file_count, shown.face_count), (2, 2));
    assert_eq!(photos_of(&id), 2);

    edit(session, &both[0], reject(&anna));
    assert_eq!(person(session, &id).unwrap().face_count, 2);
    edit(session, &both[1], assign(&ben));
    edit(session, &both[1], reject(&anna));
    let now = &faces(session, &files[1])[0];
    assert_eq!((now.person_id.as_ref(), now.by_user), (Some(&ben), true));

    session.reject_suggestion(&id, &anna).unwrap();
    let shown = person(session, &id).unwrap();
    assert_eq!(shown.rejected_person_ids, std::slice::from_ref(&anna));
    assert_eq!(shown.face_count, 1);
    // Rejected for whoever the person was merged into, too.
    session.merge_people(&anna, &ben, None).unwrap();
    assert_eq!(
        person(session, &id).unwrap().rejected_person_ids,
        std::slice::from_ref(&ben)
    );
    assert_eq!(join(session, &ben, &both[..1]), None);
}

#[tokio::test]
async fn an_answer_counts_for_the_whole_group_and_can_be_taken_back() {
    let setup = setup().await;
    let session = &setup.session;
    let files = photos(&setup, &["a", "b", "c"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(session, file)).collect();
    let anna = session.create_person(Some("Anna")).unwrap();
    let id = group(session, &all);
    let before = state(session);
    let existing = || FaceAction::Existing {
        person_id: anna.clone(),
    };

    let undo = session
        .answer_faces(&answer(&id, &all[..1], existing()))
        .unwrap();
    let rest = undo.new_group_id.clone().unwrap();
    let shown = person(session, &anna).unwrap();
    assert_eq!((shown.name.as_deref(), shown.file_count), (Some("Anna"), 2));
    let left = person(session, &rest).unwrap();
    assert_eq!((left.name, left.file_count), (None, 1));
    assert_eq!(left.rejected_person_ids, std::slice::from_ref(&anna));
    assert!(person(session, &id).is_none());
    // Already answered, maybe on another device.
    for action in [existing(), FaceAction::Ignore] {
        let again = session.answer_faces(&answer(&id, &[], action));
        assert_eq!(again, Err(ClientError::Conflict));
    }
    // A later step and then both back, in reverse order.
    let middle = state(session);
    let name = "Ben".to_owned();
    let later = session
        .answer_faces(&answer(&rest, &[], FaceAction::New { name }))
        .unwrap();
    assert_eq!(person(session, &rest).unwrap().name.as_deref(), Some("Ben"));
    assert!(session.undo_faces(&later).unwrap());
    assert_eq!(state(session), middle);
    assert!(session.undo_faces(&undo).unwrap());
    assert_eq!(state(session), before);

    // Nothing at all happens if one face is not where it was.
    edit(session, &all[0], assign(&anna));
    let moved = state(session);
    let stale = session.answer_faces(&answer(&id, &all[..1], FaceAction::Ignore));
    assert_eq!(stale, Err(ClientError::Conflict));
    let everything = session.answer_faces(&answer(&id, &all[1..], FaceAction::Ignore));
    assert!(matches!(everything, Err(ClientError::InvalidInput { .. })));
    assert_eq!(state(session), moved);

    let undo = session
        .answer_faces(&answer(&id, &[], FaceAction::Ignore))
        .unwrap();
    assert!(person(session, &id).unwrap().is_ignored);
    assert!(session.undo_faces(&undo).unwrap());
    assert_eq!(state(session), moved);
}

#[tokio::test]
async fn taking_back_never_overwrites_a_later_decision() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b"]).await;
    let both = [first(phone, &files[0]), first(phone, &files[1])];
    let anna = phone.create_person(Some("Anna")).unwrap();
    let ben = phone.create_person(Some("Ben")).unwrap();
    for face in &both {
        edit(phone, face, assign(&anna));
    }
    let tablet = second(&setup, &files).await;
    let undo = phone.remove_from_person(&anna, &both).unwrap();
    let rest = undo.new_group_id.clone().unwrap();
    let groups = [group_of(phone, &both[0]), group_of(phone, &both[1])];
    assert!(groups.contains(&Some(rest.clone())));
    assert_ne!(groups[0], groups[1], "they may be different people");
    assert_eq!(person(phone, &anna).unwrap().file_count, 0);
    pass_on(&setup, phone, &tablet, "1").await;
    assert_eq!(state(&tablet), state(phone));
    edit(&tablet, &both[1], assign(&ben));
    pass_on(&setup, &tablet, phone, "2").await;

    assert!(!phone.undo_faces(&undo).unwrap());
    pass_on(&setup, phone, &tablet, "3").await;
    for device in [phone, &tablet] {
        let of = |n: usize| faces(device, &files[n])[0].clone();
        assert_eq!(
            (of(0).person_id.as_ref(), of(0).by_user),
            (Some(&anna), true)
        );
        assert!(of(0).rejected_person_ids.is_empty());
        assert_eq!(
            (of(1).person_id.as_ref(), of(1).by_user),
            (Some(&ben), true)
        );
        assert!(
            person(device, &rest).is_none(),
            "empty groups are not shown"
        );
    }
}

#[tokio::test]
async fn whoever_was_left_out_is_sorted_and_still_comes_back() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b", "c", "d", "e", "f"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(phone, file)).collect();
    let ben = phone.create_person(Some("Ben")).unwrap();
    let id = group(phone, &all[..4]);
    let other = group(phone, &all[4..]);
    let before = state(phone);
    let new = |name: &str| FaceAction::New {
        name: name.to_owned(),
    };

    let undo = phone
        .answer_faces(&answer(&id, &all[1..4], new("Anna")))
        .unwrap();
    let alone: HashSet<_> = all[1..4].iter().map(|face| group_of(phone, face)).collect();
    assert_eq!(alone.len(), 3);
    for face in &all[1..4] {
        let shown = person(phone, &group_of(phone, face).unwrap()).unwrap();
        assert_eq!((shown.name, shown.file_count), (None, 1));
        assert_eq!(shown.rejected_person_ids, std::slice::from_ref(&id));
    }
    // The grouping puts them everywhere, only not back.
    assert_eq!(join(phone, &id, &all[1..4]), None);
    assert!(join(phone, &other, &all[1..2]).is_some());
    assert!(join(phone, &ben, &all[2..3]).is_some());
    let shown = person(phone, &other).unwrap();
    assert_eq!(shown.file_count, 3);
    assert!(
        shown.rejected_person_ids.is_empty(),
        "one stranger says nothing about the others"
    );
    // A second answer about the group it is in now, and both back.
    let middle = state(phone);
    let later = phone
        .answer_faces(&answer(&other, &all[1..2], new("Cleo")))
        .unwrap();
    assert!(join(phone, &ben, &all[1..2]).is_some());
    assert!(phone.undo_faces(&later).unwrap());
    assert_eq!(state(phone), middle);
    assert!(join(phone, &ben, &all[1..2]).is_some());
    assert!(phone.undo_faces(&undo).unwrap());
    assert_eq!(state(phone), before);

    // Somebody has looked at the group it was sorted into.
    let undo = phone
        .answer_faces(&answer(&id, &all[1..3], new("Anna")))
        .unwrap();
    assert!(join(phone, &other, &all[1..2]).is_some());
    // Steps within one millisecond get later times than the clock says.
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    phone
        .answer_faces(&answer(&other, &[], new("Cleo")))
        .unwrap();
    assert!(!phone.undo_faces(&undo).unwrap());
    assert_eq!(group_of(phone, &all[1]), Some(other));
    assert_eq!(group_of(phone, &all[2]), Some(id));
}

#[tokio::test]
async fn a_removed_group_comes_back_for_its_face() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b", "c"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(phone, file)).collect();
    let id = group(phone, &all[..2]);
    let undo = phone.remove_from_person(&id, &all[..1]).unwrap();
    // Everybody else has moved and the empty group is gone.
    let other = group(phone, &all[2..]);
    assert!(join(phone, &other, &all[1..2]).is_some());
    phone.sync().await.unwrap();
    let gone = json!({"type": "record", "id": id, "deleted": true, "revision": 50});
    setup.mock.page(&[gone], "2", false, false);
    phone.sync().await.unwrap();
    assert!(phone.undo_faces(&undo).unwrap());
    assert_eq!(group_of(phone, &all[0]).as_ref(), Some(&id));
    assert_eq!(person(phone, &id).unwrap().file_count, 1);
}

#[tokio::test]
async fn only_left_out_faces_take_a_group_apart() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b", "c", "d"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(phone, file)).collect();
    let anna = phone.create_person(Some("Anna")).unwrap();
    let id = group(phone, &all);
    assert_eq!(group(phone, &all[..1]), id, "nobody has doubted it");
    for face in &all[..3] {
        edit(phone, face, reject(&anna));
    }
    assert_eq!(group(phone, &all[1..3]), group_of(phone, &all[1]).unwrap());
    assert_eq!(group_of(phone, &all[1]), group_of(phone, &all[2]));
    assert_ne!(group_of(phone, &all[1]), Some(id.clone()));
    assert_eq!(group_of(phone, &all[3]), Some(id.clone()));
    // The id of this group comes from the first face, which now needs another one.
    let single = group(phone, &all[..1]);
    assert_ne!(single, id);
    assert_eq!(group(phone, &all[..1]), single, "alone it stays");

    // What a person has put together stays together.
    phone.merge_people(&single, &id, None).unwrap();
    let kept = FaceGrouping {
        person_id: None,
        faces: all[..1].to_vec(),
    };
    assert_eq!(phone.group_faces(&[kept]).unwrap(), [None]);
    assert_eq!(group_of(phone, &all[0]), Some(id));
}

#[tokio::test]
async fn two_devices_sort_the_left_out_alike() {
    // The group has its id from the first face, which may be left out or not.
    for left_out in [0..2, 2..4] {
        sort_on_two_devices(left_out).await;
    }
}

async fn sort_on_two_devices(left_out: std::ops::Range<usize>) {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b", "c", "d"]).await;
    let mut all: Vec<FaceRef> = files.iter().map(|file| first(phone, file)).collect();
    all.sort();
    let id = group(phone, &all);
    let tablet = second(&setup, &files).await;
    tablet.set_face_search(true).unwrap();
    let left_out = &all[left_out];
    // Both leave the same ones out before they know about each other.
    let by_phone = answer(&id, left_out, FaceAction::Ignore);
    phone.answer_faces(&by_phone).unwrap();
    let name = "Anna".to_owned();
    tablet
        .answer_faces(&answer(&id, left_out, FaceAction::New { name }))
        .unwrap();
    let pair = group(phone, left_out);
    assert_eq!(group(&tablet, left_out), pair);
    pass_on(&setup, phone, &tablet, "1").await;
    pass_on(&setup, &tablet, phone, "2").await;
    assert_eq!(state(phone), state(&tablet));
    for device in [phone, &tablet] {
        assert_eq!(join(device, &id, left_out), None);
        assert_eq!(group_of(device, &left_out[0]).as_ref(), Some(&pair));
        assert_eq!(group_of(device, &left_out[1]).as_ref(), Some(&pair));
    }
}

#[tokio::test]
async fn the_grouping_never_overrules_a_person() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b", "c", "d"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(phone, file)).collect();
    let anna = phone.create_person(Some("Anna")).unwrap();
    let ben = phone.create_person(Some("Ben")).unwrap();
    let tablet = second(&setup, &files).await;
    tablet.set_face_search(true).unwrap();

    // The same group on both devices.
    let id = group(phone, &all[1..]);
    assert_eq!(group(&tablet, &all[1..]), id);
    assert_eq!(
        group(phone, &all[1..]),
        id,
        "nothing new for the same faces"
    );

    edit(phone, &all[0], assign(&ben));
    edit(phone, &all[1], reject(&anna));
    edit(phone, &all[2], FaceChange::SetBad { is_bad: true });
    let gone = FaceRef {
        file_id: files[3].clone(),
        face_id: "0".repeat(16),
    };
    let wanted = [&all[..], &[gone]].concat();
    assert_eq!(join(phone, &anna, &wanted).as_ref(), Some(&anna));
    let person_of = |file: &String| faces(phone, file)[0].person_id.clone().unwrap();
    let people: Vec<String> = files.iter().map(person_of).collect();
    assert_eq!(people, [&ben, &id, &id, &anna].map(String::clone));
    // Someone with a name keeps every face, also one that was only guessed.
    assert_eq!(join(phone, &ben, &all[3..]), None);
    // A group that is not Anna does not become Anna by growing or by moving.
    let small = group(phone, &[refer(&faces(phone, &files[0])[1])]);
    phone.reject_suggestion(&id, &anna).unwrap();
    assert_eq!(join(phone, &anna, &all[1..2]), None);
    let moved = phone
        .group_faces(&[FaceGrouping {
            person_id: Some(small.clone()),
            faces: vec![all[1].clone()],
        }])
        .unwrap();
    assert_eq!(moved[0].as_ref(), Some(&small));
    let shown = person(phone, &small).unwrap();
    assert_eq!(shown.rejected_person_ids, std::slice::from_ref(&anna));

    phone.set_face_search(false).unwrap();
    assert_eq!(phone.group_faces(&[]), Err(ClientError::FaceSearchOff));
}

#[tokio::test]
async fn a_new_model_keeps_what_was_decided() {
    let setup = setup().await;
    let session = &setup.session;
    let files = photos(&setup, &["a"]).await;
    let (anna, ben, mia) = (
        session.create_person(Some("Anna")).unwrap(),
        session.create_person(Some("Ben")).unwrap(),
        session.create_person(Some("Mia")).unwrap(),
    );
    let face = first(session, &files[0]);
    edit(session, &face, assign(&anna));
    edit(session, &face, reject(&ben));
    edit(session, &face, reject(&mia));
    edit(session, &face, FaceChange::SetBad { is_bad: true });
    session.set_person_cover(&ben, &face).unwrap();
    let before = faces(session, &files[0])[0].clone();

    let left = |model: &str| session.files_without_faces(model, 9, false).unwrap().len();
    assert_eq!((left("m1"), left("m2")), (0, 1));
    let undo = edit(session, &face, FaceChange::SetBad { is_bad: false });
    edit(session, &face, FaceChange::SetBad { is_bad: true });
    let mut new = found(0.12);
    new.embedding = vec![1.0; 3];
    session.save_faces(&files[0], "m2", &[new]).unwrap();
    assert_eq!((left("m1"), left("m2")), (1, 0));
    let progress = session.face_progress("m2", false).unwrap();
    assert_eq!((progress.scanned, progress.total), (1, 1));
    let now = faces(session, &files[0]);
    assert_eq!(now.len(), 1);
    assert_ne!(now[0].id, before.id);
    assert_eq!(now[0].person_id, before.person_id);
    assert_eq!(now[0].rejected_person_ids, before.rejected_person_ids);
    assert_eq!(now[0].rejected_person_ids.len(), 2);
    assert!(now[0].by_user && now[0].is_bad);

    // The face it was about has another id now.
    assert!(!session.undo_faces(&undo).unwrap());
    assert_eq!(faces(session, &files[0]), now);

    let vectors = session.face_vectors("m2", None, 100).unwrap();
    assert_eq!(
        (vectors.faces.as_slice(), vectors.dimensions),
        (&now[..], 3)
    );
    assert_eq!(vectors.values, 1.0_f32.to_le_bytes().repeat(3));
    assert_eq!(vectors.next_after, None);
    assert!(
        session
            .face_vectors("m1", None, 9)
            .unwrap()
            .faces
            .is_empty()
    );
}

#[tokio::test]
async fn a_new_model_sorts_anew_what_nobody_has_decided() {
    let setup = setup().await;
    let session = &setup.session;
    let files = photos(&setup, &["a", "b", "c", "d"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(session, file)).collect();
    let guess = group(session, &all[..2]);
    let named = group(session, &all[2..]);
    session.rename_person(&named, "Anna").unwrap();

    // The same model again keeps the groups.
    session.save_faces(&files[0], "m1", &[found(0.1)]).unwrap();
    assert_eq!(group_of(session, &first(session, &files[0])), Some(guess));
    for file in &files {
        session.save_faces(file, "m2", &[found(0.12)]).unwrap();
    }
    let now = |file: &str| group_of(session, &first(session, file));
    assert_eq!((now(&files[0]), now(&files[1])), (None, None));
    assert_eq!(now(&files[2]), Some(named.clone()));
    assert_eq!(now(&files[3]), Some(named));
}

#[tokio::test]
async fn guesses_of_an_old_model_do_not_come_back() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b", "c", "d", "e", "f"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(phone, file)).collect();
    let anna = phone.create_person(Some("Anna")).unwrap();
    group(phone, &all[..2]);
    let tablet = second(&setup, &files).await;
    tablet.set_face_search(true).unwrap();
    let now = |device: &Session, n: usize| group_of(device, &first(device, &files[n]));

    for file in &files {
        phone.save_faces(file, "m2", &[found(0.12)]).unwrap();
    }
    // The tablet still has the old model and sorts later. Its person decides about one photo.
    let late = group(&tablet, &all[..3]);
    assert_eq!(now(&tablet, 2), Some(late));
    edit(&tablet, &all[3], assign(&anna));
    pass_on(&setup, &tablet, phone, "1").await;
    for n in 0..3 {
        assert_eq!(now(phone, n), None);
    }
    assert_eq!(now(phone, 3), Some(anna));

    // It gets the new model without knowing what the phone has sorted with it.
    let fresh: Vec<FaceRef> = files.iter().map(|file| first(phone, file)).collect();
    let good = group(phone, &fresh[..2]);
    for file in &files {
        tablet.save_faces(file, "m2", &[found(0.12)]).unwrap();
    }
    pass_on(&setup, phone, &tablet, "2").await;
    pass_on(&setup, &tablet, phone, "3").await;
    for device in [phone, &tablet] {
        assert_eq!(now(device, 0).as_ref(), Some(&good));
        assert_eq!(now(device, 1).as_ref(), Some(&good));
        assert_eq!(now(device, 2), None);
    }
    assert_eq!(state(phone), state(&tablet));
}

#[tokio::test]
async fn a_new_model_takes_apart_what_has_lost_its_name() {
    let setup = setup().await;
    let session = &setup.session;
    let files = photos(&setup, &["a", "b"]).await;
    let all: Vec<FaceRef> = files.iter().map(|file| first(session, file)).collect();
    let (one, other) = (group(session, &all[..1]), group(session, &all[1..]));
    session.merge_people(&other, &one, None).unwrap();
    let scan = |model: &str| {
        for file in &files {
            session.save_faces(file, model, &[found(0.1)]).unwrap();
        }
    };
    let groups = || {
        files
            .iter()
            .map(|file| group_of(session, &first(session, file)))
    };

    scan("m2");
    assert!(groups().all(|group| group.as_ref() == Some(&one)));
    session.rename_person(&one, "Anna").unwrap();
    session.rename_person(&one, "").unwrap();
    scan("m3");
    assert!(groups().all(|group| group.is_none()));
    let again = group(session, &[first(session, &files[0])]);
    assert_eq!(groups().collect::<Vec<_>>(), [Some(again), None]);
}

#[tokio::test]
async fn vectors_come_in_parts_and_a_crowd_fits() {
    let setup = setup().await;
    let session = &setup.session;
    let files = photos(&setup, &["a", "b", "c"]).await;
    let mut after = None;
    let mut seen = Vec::new();
    loop {
        let part = session.face_vectors("m1", after.as_deref(), 1).unwrap();
        assert_eq!(part.values.len(), part.faces.len() * 8);
        seen.extend(part.faces);
        after = part.next_after;
        if after.is_none() {
            break;
        }
    }
    seen.sort_by_key(refer);
    assert_eq!(seen, session.all_faces().unwrap());

    let crowd: Vec<DetectedFace> = (0..400)
        .map(|n| DetectedFace {
            area: FaceBox {
                x: f64::from(n) / 500.0,
                y: 0.5,
                width: 0.001 + f64::from(n) / 10_000.0,
                height: 0.01,
            },
            score: 0.5,
            embedding: vec![0.1; 512],
        })
        .collect();
    session.save_faces(&files[0], "m3", &crowd).unwrap();
    assert_eq!(session.faces_in_file(&files[0]).unwrap().len(), 400);
    let vectors = session.face_vectors("m3", None, 9).unwrap();
    assert!((50..400).contains(&vectors.faces.len()));
    assert!(vectors.faces.iter().all(|face| face.area.width > 0.03));
}

#[tokio::test]
async fn deleted_face_data_does_not_rise_again() {
    let setup = setup().await;
    let phone = &setup.session;
    let files = photos(&setup, &["a", "b"]).await;
    let face = first(phone, &files[0]);
    let anna = phone.create_person(Some("Anna")).unwrap();
    edit(phone, &face, assign(&anna));
    let tablet = second(&setup, &files).await;
    tablet.set_face_search(true).unwrap();
    let old = saved_records(&setup.mock);

    // The tablet has no connection and goes on.
    let ben = tablet.create_person(Some("Ben")).unwrap();
    edit(&tablet, &first(&tablet, &files[1]), assign(&ben));
    tablet.rename_person(&anna, "Anna Maria").unwrap();
    phone.delete_face_data().unwrap();
    assert_eq!(state(phone), (vec![], vec![]));
    assert!(!phone.is_face_search_on().unwrap());
    let refused = phone.save_faces(&files[0], "m1", &[found(0.1)]);
    assert_eq!(refused, Err(ClientError::FaceSearchOff));

    phone.sync().await.unwrap();
    let sent = setup.mock.body("POST /v1/records");
    let marker: Vec<Value> = sent["records"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|record| !record["sealed"].is_null())
        .map(|record| {
            json!({"type": "record", "id": record["id"], "revision": 2,
            "sealed": record["sealed"]})
        })
        .collect();
    assert_eq!(marker.len(), 1);
    // Changed locally and deleted by the phone: only the note decides.
    setup.mock.page(&marker, "1", false, false);
    tablet.sync().await.unwrap();
    assert_eq!(state(&tablet), (vec![], vec![]));
    assert!(!tablet.is_face_search_on().unwrap());
    let sent = setup.mock.body("POST /v1/records");
    let records = sent["records"].as_array().unwrap();
    assert!(records.len() >= 4);
    assert!(records.iter().all(|record| record["sealed"].is_null()));

    // Old records that arrive after the note are deleted again.
    let mut late = old;
    for record in &mut late {
        record["revision"] = 9.into();
    }
    setup.mock.page(&late, "2", false, false);
    phone.sync().await.unwrap();
    assert_eq!(state(phone), (vec![], vec![]));
    // And a new start works, also on a device that joins later.
    phone.set_face_search(true).unwrap();
    phone.save_faces(&files[0], "m1", &[found(0.1)]).unwrap();
    let mia = phone.create_person(Some("Mia")).unwrap();
    edit(phone, &first(phone, &files[0]), assign(&mia));
    second(&setup, &files).await;
}

#[tokio::test]
async fn faces_go_with_their_photo() {
    let setup = setup().await;
    let (mock, session) = (&setup.mock, &setup.session);
    let files = photos(&setup, &["a", "b"]).await;
    let tablet = second(&setup, &files).await;
    mock.rule(|request| (request.line == "POST /v1/files/delete").then_some((204, Value::Null)));
    session
        .delete_forever(std::slice::from_ref(&files[0]))
        .await
        .unwrap();
    assert_eq!(session.all_faces().unwrap().len(), 2);
    let deleted = |mock: &Mock| -> usize {
        let world = mock.0.lock().unwrap();
        let sent = world
            .requests
            .iter()
            .filter(|r| r.line == "POST /v1/records");
        sent.flat_map(|request| request.body["records"].as_array().unwrap())
            .filter(|record| record["sealed"].is_null())
            .count()
    };
    assert_eq!(deleted(mock), 0);
    session.sync().await.unwrap();
    session.sync().await.unwrap();
    assert_eq!(deleted(mock), 1);
    assert!(session.faces_in_file(&files[0]).unwrap().is_empty());
    let refused = session.save_faces(&files[0], "m1", &[found(0.1)]);
    assert!(refused.is_err());

    // The other device hears about the photo first.
    let gone = json!({"type": "file", "id": files[0], "deleted": true, "revision": 50});
    mock.page(&[gone], "1", false, false);
    tablet.sync().await.unwrap();
    assert!(tablet.faces_in_file(&files[0]).unwrap().is_empty());
    assert_eq!(tablet.all_faces().unwrap().len(), 2);
}

#[tokio::test]
async fn what_was_decided_about_a_group_without_a_name_counts_too() {
    let setup = setup().await;
    let session = &setup.session;
    let files = photos(&setup, &["a", "b"]).await;
    let both = [first(session, &files[0]), first(session, &files[1])];
    let anna = session.create_person(Some("Anna")).unwrap();
    let ben = session.create_person(Some("Ben")).unwrap();
    let id = group(session, &both);
    // Only the group is not Anna, its faces say nothing about it.
    session.reject_suggestion(&id, &anna).unwrap();
    assert_eq!(join(session, &anna, &both), None);
    // One face was put there by a person, the other one may still move.
    edit(session, &both[0], assign(&id));
    assert_eq!(join(session, &ben, &both).as_ref(), Some(&ben));
    let person_of = |file: &String| faces(session, file)[0].person_id.clone();
    assert_eq!(person_of(&files[0]), Some(id));
    assert_eq!(person_of(&files[1]), Some(ben));
}
