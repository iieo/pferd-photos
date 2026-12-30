//! Merges two versions of a private record. Both devices get the same result, whichever
//! side is "mine", so they never keep overwriting each other.

use serde_json::{Map, Value};

const DAY_MS: i64 = 24 * 60 * 60 * 1000;

/// `now` limits timestamps from devices whose clock is far ahead.
pub fn merge(a: &Value, b: &Value, now: i64) -> Value {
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

fn merge_faces(a: &Value, b: &Value, now: i64) -> Value {
    let scanned = |record: &Value| {
        record
            .get("scanned_at")
            .and_then(Value::as_i64)
            .unwrap_or(0)
    };
    if a.get("model") == b.get("model") {
        let mut merged = merge_value(a, b, now);
        if let Some(faces) = merged.get_mut("faces").and_then(Value::as_object_mut) {
            for (id, face) in faces.iter_mut() {
                let side = |record: &'_ Value| record.get("faces")?.get(id).cloned();
                if let (Some(a), Some(b)) = (side(a), side(b)) {
                    assign(face, &a, &b, now);
                }
            }
            // What a later look with the same model no longer finds is gone.
            let newest = match scanned(a).cmp(&scanned(b)) {
                std::cmp::Ordering::Greater => a.get("faces"),
                std::cmp::Ordering::Less => b.get("faces"),
                std::cmp::Ordering::Equal => None,
            };
            if let Some(newest) = newest.and_then(Value::as_object) {
                faces.retain(|id, _| newest.contains_key(id));
            }
        }
        return merged;
    }
    let (new, old) = match scanned(a).cmp(&scanned(b)) {
        std::cmp::Ordering::Greater => (a, b),
        std::cmp::Ordering::Less => (b, a),
        std::cmp::Ordering::Equal if std::ptr::eq(larger(a, b), a) => (a, b),
        std::cmp::Ordering::Equal => (b, a),
    };
    let mut merged = new.clone();
    let empty = Map::new();
    let old_faces = old
        .get("faces")
        .and_then(Value::as_object)
        .unwrap_or(&empty);
    if let Some(faces) = merged.get_mut("faces").and_then(Value::as_object_mut) {
        for face in faces.values_mut() {
            let best = old_faces
                .values()
                .map(|old| (overlap(face, old), old))
                .max_by(|x, y| x.0.total_cmp(&y.0));
            if let Some((area, old)) = best
                && area > 0.5
            {
                let own = face.clone();
                assign(face, &own, old, now);
                for field in ["rejected", "bad"] {
                    if let (Some(theirs), Some(map)) = (old.get(field), face.as_object_mut()) {
                        let value = match map.get(field) {
                            Some(mine) => merge_value(mine, theirs, now),
                            None => theirs.clone(),
                        };
                        map.insert(field.to_owned(), value);
                    }
                }
            }
        }
    }
    merged
}

/// What a person decided beats what a model guessed, however old it is.
fn assign(target: &mut Value, a: &Value, b: &Value, now: i64) {
    let rank = |face: &Value| {
        let by_user = face
            .get("by_user")
            .and_then(|by| by.get("value"))
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let person = face.get("person")?;
        Some((by_user, stamp(person, now)?, canonical(person)))
    };
    let source = if rank(a) >= rank(b) { a } else { b };
    let Some(target) = target.as_object_mut() else {
        return;
    };
    for field in ["person", "by_user"] {
        match source.get(field) {
            Some(value) => target.insert(field.to_owned(), value.clone()),
            None => target.remove(field),
        };
    }
}

/// Intersection over union of two boxes.
fn overlap(a: &Value, b: &Value) -> f64 {
    let corners = |face: &Value| {
        let numbers: Vec<f64> = face
            .get("box")?
            .as_array()?
            .iter()
            .filter_map(Value::as_f64)
            .collect();
        let [x, y, w, h] = <[f64; 4]>::try_from(numbers).ok()?;
        Some((x, y, x + w, y + h, w * h))
    };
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
    use serde_json::json;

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
}
