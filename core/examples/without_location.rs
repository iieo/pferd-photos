//! Writes a photo or video the way others get it, to look at it with other programs:
//! `cargo run --example without_location -- photo.jpg shared.jpg`
//! It also checks that the original comes back.

use std::{error::Error, fs, io::Cursor};

use photo_core::{
    Key,
    location::{FileSource, find},
};

fn main() -> Result<(), Box<dyn Error>> {
    let paths: Vec<String> = std::env::args().skip(1).collect();
    let [from, to] = paths.as_slice() else {
        return Err("two paths".into());
    };
    let original = fs::read(from)?;
    let found = find(
        &mut FileSource::new(Cursor::new(&original))?,
        Key::generate()?,
    )?;
    println!(
        "clean: {}, patches: {}, hidden: {} parts and {} tracks",
        found.is_clean,
        found.edits.patches.len(),
        found.removed.ranges.len(),
        found.removed.tables.len()
    );
    for range in &found.removed.ranges {
        println!("  {}..{}", range.start, range.end);
    }
    let mut shared = original.clone();
    found.edits.apply(0, &mut shared)?;
    fs::write(to, &shared)?;
    let back = found
        .removed
        .restore(&mut FileSource::new(Cursor::new(shared.clone()))?)?;
    back.apply(0, &mut shared)?;
    if shared != original {
        return Err("the original does not come back".into());
    }
    Ok(())
}
