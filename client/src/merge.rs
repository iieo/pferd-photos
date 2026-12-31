//! Merges two versions of a private record. Both devices get the same result, whichever
//! side is "mine", so they never keep overwriting each other.

use serde_json::{Map, Value, json};

const DAY_MS: i64 = 24 * 60 * 60 * 1000;

/// `now` limits timestamps from devices whose clock is far ahead.
pub fn merge(a: &Value, b: &Value, now: i64) -> Value {
    // Everything about faces was deleted between these two.
    let generation = |record: &Value| record.get("generation").and_then(Value::as_i64);
    let (of_a, of_b) = (generation(a).unwrap_or(0), generation(b).unwrap_or(0));
    if of_a != of_b && kind(a).is_some_and(|kind| crate::faces::KINDS.contains(&kind)) {
        return if of_a > of_b { a } else { b }.clone();
    }
    if kind(a) == Some("faces") && kind(b) == Some("faces") {
        return merge_faces(a, b, now);
    }
    merge_value(a, b, now)
}

fn kind(value: &Value) -> Option<&str> {
    value.get("kind")?.as_str()
}

fn merge_value(a: &Value, b: &Value, now: i64) -> Value {
    match (a, b) {
        (Value::Object(a_map), Value::Object(b_map)) => {
            if let (Some(a_at), Some(b_at)) = (stamp(a, now), stamp(b, now)) {
                return pick(a, a_at, b, b_at).clone();
            }
            let mut merged = a_map.clone();
            for (key, theirs) in b_map {
                let value = match a_map.get(key) {
                    Some(mine) => merge_value(mine, theirs, now),
                    None => theirs.clone(),
                };
                merged.insert(key.clone(), value);
            }
            Value::Object(merged)
        }
        _ => larger(a, b).clone(),
    }
}

/// The timestamp of a `{value, at}` pair.
fn stamp(value: &Value, now: i64) -> Option<i64> {
    value.get("value")?;
    let at = value.get("at")?.as_i64()?;
    Some(if at > now.saturating_add(DAY_MS) {
        now
    } else {
        at
    })
}

fn pick<'a>(a: &'a Value, a_at: i64, b: &'a Value, b_at: i64) -> &'a Value {
    match a_at.cmp(&b_at) {
        std::cmp::Ordering::Greater => a,
        std::cmp::Ordering::Less => b,
        std::cmp::Ordering::Equal => larger(a, b),
    }
}

/// Numbers by size, everything else by its text.
fn larger<'a>(a: &'a Value, b: &'a Value) -> &'a Value {
    let a_wins = match (a.as_f64(), b.as_f64()) {
        (Some(x), Some(y)) if x != y => x > y,
        _ => canonical(a) >= canonical(b),
    };
    if a_wins { a } else { b }
}

/// JSON with sorted keys. `serde_json` only sorts them when no other crate in the build turns
/// that off, and both devices have to agree.
fn canonical(value: &Value) -> String {
    match value {
        Value::Object(map) => {
            let mut entries: Vec<_> = map.iter().collect();
            entries.sort_by_key(|(key, _)| *key);
            let parts: Vec<String> = entries
                .into_iter()
                .map(|(key, value)| format!("{}:{}", Value::from(key.as_str()), canonical(value)))
                .collect();
            format!("{{{}}}", parts.join(","))
        }
        Value::Array(items) => {
            let parts: Vec<String> = items.iter().map(canonical).collect();
            format!("[{}]", parts.join(","))
        }
        other => other.to_string(),
    }
}

/// The newest scan says which faces there are. What was decided about the earlier ones goes
/// over to the same faces, or to those in the same place: another model gives them other ids.
fn merge_faces(a: &Value, b: &Value, now: i64) -> Value {
    let scanned = |record: &Value| {
        let at = record.get("scanned_at").and_then(Value::as_i64);
        at.unwrap_or(0)
    };
    // Two states of the same scan.
    let is_same_scan = a.get("model") == b.get("model") && scanned(a) == scanned(b);
    let is_a_newer = match scanned(a).cmp(&scanned(b)) {
        std::cmp::Ordering::Greater => true,
        std::cmp::Ordering::Less => false,
        std::cmp::Ordering::Equal => canonical(a) >= canonical(b),
    };
    let (new, old) = if is_a_newer { (a, b) } else { (b, a) };
    // What was guessed with another model says nothing about the new numbers, however late.
    let is_other_model = a.get("model") != b.get("model");
    let forget_guess = |face: &Value, old: &mut Value| {
        if is_other_model
            && face.get("person").is_some()
            && !is_by_user(old)
            && let Some(old) = old.as_object_mut()
        {
            old.remove("person");
            old.remove("by_user");
        }
    };
    let empty = Map::new();
    let faces_of = |record: &'_ Value| record.get("faces").and_then(Value::as_object).cloned();
    let new_faces = faces_of(new).unwrap_or_else(|| empty.clone());
    let mut old_faces = faces_of(old).unwrap_or(empty);

    let mut faces = Map::new();
    let mut open = Vec::new();
    for (id, face) in &new_faces {
        match old_faces.remove(id) {
            Some(mut old) => {
                forget_guess(face, &mut old);
                let mut merged = merge_value(face, &old, now);
                // What the scan has measured stays as it is.
                for field in ["box", "score", "embedding"] {
                    copy(&mut merged, face, field);
                }
                decide(&mut merged, face, &old, now);
                faces.insert(id.clone(), merged);
            }
            None => {
                open.push(id);
                faces.insert(id.clone(), face.clone());
            }
        }
    }
    let mut pairs: Vec<(f64, &String, String)> = Vec::new();
    for id in open {
        for (old_id, old) in &old_faces {
            if let Some(share) = new_faces.get(id).and_then(|new| same_place(new, old)) {
                pairs.push((share, id, old_id.clone()));
            }
        }
    }
    pairs.sort_by(|x, y| {
        y.0.total_cmp(&x.0)
            .then_with(|| (x.1, &x.2).cmp(&(y.1, &y.2)))
    });
    let mut taken = std::collections::HashSet::new();
    for (_, id, old_id) in pairs {
        if taken.contains(id) {
            continue;
        }
        // Every face goes over once, to the one that fits best.
        let (Some(face), Some(mut old)) = (new_faces.get(id), old_faces.remove(&old_id)) else {
            continue;
        };
        forget_guess(face, &mut old);
        taken.insert(id);
        let mut merged = face.clone();
        for field in ["rejected", "bad", "cleared"] {
            if let (Some(theirs), Some(map)) = (old.get(field), merged.as_object_mut()) {
                let value = match map.get(field) {
                    Some(mine) => merge_value(mine, theirs, now),
                    None => theirs.clone(),
                };
                map.insert(field.to_owned(), value);
            }
        }
        decide(&mut merged, face, &old, now);
        faces.insert(id.clone(), merged);
    }
    for (id, mut face) in old_faces {
        if is_same_scan {
            faces.insert(id, face);
        } else if is_named(&face) {
            // Not found anymore, but a person has said who is there. The numbers may come from
            // another model.
            if let Some(map) = face.as_object_mut() {
                map.remove("embedding");
            }
            faces.insert(id, face);
        }
    }
    let mut merged = merge_value(a, b, now);
    for field in ["model", "scanned_at"] {
        copy(&mut merged, new, field);
    }
    if let Some(map) = merged.as_object_mut() {
        map.insert("faces".to_owned(), faces.into());
    }
    merged
}

fn copy(target: &mut Value, source: &Value, field: &str) {
    if let Some(target) = target.as_object_mut() {
        match source.get(field) {
            Some(value) => target.insert(field.to_owned(), value.clone()),
            None => target.remove(field),
        };
    }
}

fn is_by_user(face: &Value) -> bool {
    let by = face.get("by_user").and_then(|by| by.get("value"));
    by.and_then(Value::as_bool).unwrap_or(false)
}

fn is_named(face: &Value) -> bool {
    let person = face.get("person").and_then(|person| person.get("value"));
    is_by_user(face) && person.is_some_and(Value::is_string)
}

/// Where the face belongs. What a person decided beats what a model guessed, however old it
/// is, and is only replaced by a later decision: `cleared` and `rejected` are decisions too.
/// `target` already has those of both sides.
fn decide(target: &mut Value, a: &Value, b: &Value, now: i64) {
    let is_on = |state: &Value| state.get("value").and_then(Value::as_bool) == Some(true);
    let cleared_at = target
        .get("cleared")
        .filter(|cleared| is_on(cleared))
        .and_then(|cleared| stamp(cleared, now));
    let rejected_at = |person: &str| {
        let state = target.get("rejected")?.get(person)?;
        stamp(state, now).filter(|_| is_on(state))
    };
    let rank = |face: &Value| {
        let person = face.get("person")?;
        let at = stamp(person, now)?;
        let by_user = is_by_user(face);
        let is_valid = person
            .get("value")
            .and_then(Value::as_str)
            .is_none_or(|name| {
                cleared_at.is_none_or(|cleared| cleared < at)
                    && rejected_at(name).is_none_or(|rejected| by_user && rejected < at)
            });
        Some((is_valid, by_user, at, canonical(person)))
    };
    let (rank, source) = {
        let (rank_a, rank_b) = (rank(a), rank(b));
        if rank_a >= rank_b {
            (rank_a, a)
        } else {
            (rank_b, b)
        }
    };
    for field in ["person", "by_user"] {
        copy(target, source, field);
    }
    let Some((is_valid, by_user, at, _)) = rank else {
        return;
    };
    let Some(map) = target.as_object_mut() else {
        return;
    };
    if !is_valid {
        map.insert("person".to_owned(), json!({"value": null, "at": at}));
        map.insert("by_user".to_owned(), json!({"value": false, "at": at}));
        return;
    }
    let person = map.get("person").and_then(|person| person.get("value"));
    let person = person.and_then(Value::as_str).map(str::to_owned);
    if let (true, Some(person)) = (by_user, person)
        && let Some(state) = map
            .get_mut("rejected")
            .and_then(|rejected| rejected.get_mut(&person))
        && is_on(state)
    {
        *state = json!({"value": false, "at": at});
    }
}

/// How well two boxes fit, `None` if they do not show the same face. Models draw them more or
/// less tightly, so it is also enough if each has the middle of the other inside.
fn same_place(a: &Value, b: &Value) -> Option<f64> {
    let share = overlap(a, b);
    let holds_middle = |outer: &Value, inner: &Value| {
        let (Some(outer), Some(inner)) = (corners(outer), corners(inner)) else {
            return false;
        };
        let (x, y) = (
            f64::midpoint(inner.0, inner.2),
            f64::midpoint(inner.1, inner.3),
        );
        (outer.0..=outer.2).contains(&x) && (outer.1..=outer.3).contains(&y)
    };
    let fits = share > 0.5 || share > 0.25 && holds_middle(a, b) && holds_middle(b, a);
    fits.then_some(share)
}

/// Left, top, right, bottom and the area.
fn corners(face: &Value) -> Option<(f64, f64, f64, f64, f64)> {
    let numbers: Vec<f64> = face
        .get("box")?
        .as_array()?
        .iter()
        .filter_map(Value::as_f64)
        .collect();
    let [x, y, w, h] = <[f64; 4]>::try_from(numbers).ok()?;
    Some((x, y, x + w, y + h, w * h))
}

/// Intersection over union of two boxes.
fn overlap(a: &Value, b: &Value) -> f64 {
    let (Some(a), Some(b)) = (corners(a), corners(b)) else {
        return 0.0;
    };
    let width = (a.2.min(b.2) - a.0.max(b.0)).max(0.0);
    let height = (a.3.min(b.3) - a.1.max(b.1)).max(0.0);
    let shared = width * height;
    let total = a.4 + b.4 - shared;
    if total > 0.0 { shared / total } else { 0.0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_000_000_000_000;

    fn both(a: &Value, b: &Value) -> Value {
        let merged = merge(a, b, NOW);
        assert_eq!(merged, merge(b, a, NOW), "order must not matter");
        assert_eq!(
            merge(&merged, a, NOW),
            merged,
            "merging again changes nothing"
        );
        merged
    }

    #[test]
    fn newer_value_wins_and_maps_are_united() {
        let a = json!({"v": 1, "kind": "stack", "members": {
            "f1": {"value": true, "at": 10}, "f2": {"value": true, "at": 10}},
            "best": {"value": "f1", "at": 10}});
        let b = json!({"v": 1, "kind": "stack", "members": {
            "f1": {"value": false, "at": 20}, "f3": {"value": true, "at": 5}},
            "best": {"value": "f3", "at": 5}, "new_field": 1});
        assert_eq!(
            both(&a, &b),
            json!({"v": 1, "kind": "stack", "members": {
                "f1": {"value": false, "at": 20}, "f2": {"value": true, "at": 10},
                "f3": {"value": true, "at": 5}},
                "best": {"value": "f1", "at": 10}, "new_field": 1})
        );
    }

    #[test]
    fn ties_and_wrong_clocks() {
        let on = |value: bool, at: i64| json!({"on": {"value": value, "at": at}});
        assert_eq!(both(&on(true, 7), &on(false, 7)), on(true, 7));
        // A clock in the year 5000 does not win forever.
        let ahead = on(true, NOW * 100);
        assert_eq!(both(&ahead, &on(false, NOW + 1)), on(false, NOW + 1));
    }

    fn faces(model: &str, scanned: i64, person: &str, by_user: bool, at: i64) -> Value {
        json!({"v": 1, "kind": "faces", "model": model, "scanned_at": scanned, "faces": {
            format!("{model}-id"): {"box": [0.1, 0.1, 0.2, 0.2],
                "person": {"value": person, "at": at}, "by_user": {"value": by_user, "at": at}}}})
    }

    #[test]
    fn a_decision_by_the_user_beats_a_later_guess() {
        let user = faces("m1", 1, "anna", true, 10);
        let guess = faces("m1", 2, "ben", false, 99);
        let merged = both(&user, &guess);
        assert_eq!(merged["faces"]["m1-id"]["person"]["value"], "anna");
        assert_eq!(merged["faces"]["m1-id"]["by_user"]["value"], true);
    }

    #[test]
    fn a_new_model_keeps_the_names() {
        let old = faces("m1", 1, "anna", true, 10);
        let new = faces("m2", 2, "ben", false, 99);
        let merged = merge(&old, &new, NOW);
        assert_eq!(merged, merge(&new, &old, NOW));
        assert_eq!(merged["model"], "m2");
        assert_eq!(merged["faces"].as_object().unwrap().len(), 1);
        assert_eq!(merged["faces"]["m2-id"]["person"]["value"], "anna");
    }

    fn one(scanned: i64, face: &Value) -> Value {
        json!({"v": 1, "kind": "faces", "model": "m1", "scanned_at": scanned,
            "faces": {"f": face}})
    }

    fn at(value: &str, at: i64) -> Value {
        json!({"value": value, "at": at})
    }

    fn on(is_on: bool, at: i64) -> Value {
        json!({"value": is_on, "at": at})
    }

    #[test]
    fn a_later_rejection_beats_an_assignment() {
        let anna = json!({"person": at("anna", 10), "by_user": on(true, 10)});
        // From a device that knew about the assignment, and from one that did not.
        for rejection in [
            json!({"person": {"value": null, "at": 21}, "by_user": on(false, 21),
                "cleared": on(true, 20), "rejected": {"anna": on(true, 20)}}),
            json!({"rejected": {"anna": on(true, 20)}}),
        ] {
            let merged = both(&one(1, &anna), &one(1, &rejection));
            let face = &merged["faces"]["f"];
            assert_eq!(face["person"]["value"], Value::Null, "{face}");
            assert_eq!(face["by_user"]["value"], false);
            assert_eq!(face["rejected"]["anna"]["value"], true);
        }
        // Taken out without saying who it is not.
        let cleared = json!({"person": {"value": null, "at": 21}, "by_user": on(false, 21),
            "cleared": on(true, 20)});
        let merged = both(&one(1, &anna), &one(1, &cleared));
        assert_eq!(merged["faces"]["f"]["person"]["value"], Value::Null);
        // Only a guess, which knows less than a person.
        let guess = json!({"person": at("ben", 99), "by_user": on(false, 99)});
        let merged = both(&one(1, &anna), &one(1, &guess));
        assert_eq!(merged["faces"]["f"]["person"]["value"], "anna");
        // A guess that was turned down before does not come back either.
        let guess = json!({"person": at("anna", 99), "by_user": on(false, 99)});
        let rejected = json!({"rejected": {"anna": on(true, 20)}});
        let merged = both(&one(1, &guess), &one(1, &rejected));
        assert_eq!(merged["faces"]["f"]["person"]["value"], Value::Null);
        // And a later assignment takes the rejection back.
        let later = json!({"person": at("anna", 30), "by_user": on(true, 30)});
        let merged = both(&one(1, &later), &one(1, &rejected));
        assert_eq!(merged["faces"]["f"]["person"]["value"], "anna");
        assert_eq!(merged["faces"]["f"]["rejected"]["anna"], on(false, 30));
    }

    #[test]
    fn a_new_model_keeps_all_decisions() {
        let record = |model: &str, scanned: i64, faces: Value| {
            json!({"v": 1, "kind": "faces", "model": model, "scanned_at": scanned,
                "faces": faces})
        };
        let old = record(
            "m1",
            1,
            json!({
                "a": {"box": [0.1, 0.1, 0.2, 0.2], "embedding": "AAAA", "bad": on(true, 5),
                    "person": at("anna", 5), "by_user": on(true, 5),
                    "rejected": {"ben": on(true, 6), "mia": on(true, 7), "leo": on(false, 8)}},
                // Next to it, and drawn less tightly by the new model.
                "b": {"box": [0.4, 0.1, 0.2, 0.2], "person": at("group", 5)},
                // Not found by the new model.
                "c": {"box": [0.7, 0.7, 0.1, 0.1], "embedding": "AAAA",
                    "person": at("ben", 5), "by_user": on(true, 5)},
                "d": {"box": [0.7, 0.1, 0.1, 0.1], "person": at("group", 5)},
            }),
        );
        let new = record(
            "m2",
            2,
            json!({
                "x": {"box": [0.11, 0.1, 0.2, 0.2], "embedding": "BBBB"},
                "y": {"box": [0.37, 0.05, 0.27, 0.3], "embedding": "BBBB"},
                "z": {"box": [0.12, 0.14, 0.2, 0.2], "embedding": "BBBB"},
            }),
        );
        let merged = both(&old, &new);
        let faces = merged["faces"].as_object().unwrap();
        assert_eq!(faces.keys().collect::<Vec<_>>(), ["c", "x", "y", "z"]);
        let (x, before) = (&faces["x"], &old["faces"]["a"]);
        for field in ["person", "by_user", "bad", "rejected"] {
            assert_eq!(x[field], before[field], "{field}");
        }
        assert_eq!(x["embedding"], "BBBB");
        assert_eq!(faces["y"]["person"]["value"], "group");
        assert!(
            faces["z"].get("person").is_none(),
            "one face stays one face"
        );
        assert!(faces["c"].get("embedding").is_none());
        assert_eq!(faces["c"]["person"]["value"], "ben");
        // The next model finds that one again.
        let next = record("m3", 3, json!({"n": {"box": [0.7, 0.7, 0.1, 0.11]}}));
        let merged = both(&merged, &next);
        assert_eq!(merged["faces"]["n"]["person"]["value"], "ben");
        assert!(merged["faces"].get("c").is_none());
    }

    #[test]
    fn what_was_deleted_does_not_flow_into_what_is_new() {
        let old = one(
            9,
            &json!({"person": at("anna", 10), "by_user": on(true, 10)}),
        );
        let mut new = one(1, &json!({}));
        new["generation"] = 1.into();
        assert_eq!(both(&old, &new), new);
    }
}
