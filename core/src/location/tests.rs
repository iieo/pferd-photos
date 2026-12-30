#![allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::io::Cursor;

use proptest::prelude::*;

use super::*;

/// Stands for every kind of place in these tests.
const PLACE: &[u8] = b"+48.1374+011.5755/";

fn source(file: &[u8]) -> FileSource<Cursor<&[u8]>> {
    FileSource::new(Cursor::new(file)).unwrap()
}

fn search(file: &[u8]) -> Found {
    find(&mut source(file), Key::from_bytes([7; 32])).unwrap()
}

fn has(file: &[u8], part: &[u8]) -> bool {
    memchr::memmem::find(file, part).is_some()
}

/// The file as others get it. The owner gets the original back.
fn shared(file: &[u8]) -> Vec<u8> {
    let found = search(file);
    assert!(found.is_clean);
    let mut shared = file.to_vec();
    // In pieces, like an upload.
    for (n, piece) in shared.chunks_mut(37).enumerate() {
        found.edits.apply(n as u64 * 37, piece).unwrap();
    }
    let edits = Edits::from_bytes(&found.edits.to_bytes()).unwrap();
    let mut again = file.to_vec();
    edits.apply(0, &mut again).unwrap();
    assert_eq!(again, shared);
    let removed = Removed::from_bytes(&found.removed.to_bytes()).unwrap();
    let back = removed.restore(&mut source(&shared)).unwrap();
    let mut original = shared.clone();
    back.apply(0, &mut original).unwrap();
    assert_eq!(original, file);
    shared
}

fn boxed(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let length = u32::try_from(body.len() + 8).unwrap();
    [&length.to_be_bytes()[..], kind, body].concat()
}

fn full(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
    boxed(kind, &[&[0; 4], body].concat())
}

fn words(words: &[u32]) -> Vec<u8> {
    words.iter().flat_map(|word| word.to_be_bytes()).collect()
}

fn track(id: u32, handler: &[u8; 4], entry: &[u8], samples: &[(u32, u32)]) -> Vec<u8> {
    let sizes: Vec<u32> = samples.iter().map(|(_, size)| *size).collect();
    let places: Vec<u32> = samples.iter().map(|(at, _)| *at).collect();
    let count = u32::try_from(samples.len()).unwrap();
    let table = boxed(
        b"stbl",
        &[
            full(b"stsd", &[words(&[1]), entry.to_vec()].concat()),
            full(b"stts", &words(&[1, count, 1])),
            full(b"stsc", &words(&[1, 1, 1, 1])),
            full(b"stsz", &[words(&[0, count]), words(&sizes)].concat()),
            full(b"stco", &[words(&[count]), words(&places)].concat()),
        ]
        .concat(),
    );
    let handler = [&[0; 4][..], handler, &[0; 12], PLACE, b"\0"].concat();
    let media = [
        full(b"mdhd", &[0; 20]),
        full(b"hdlr", &handler),
        boxed(b"minf", &[full(b"vmhd", &[0; 8]), table].concat()),
    ];
    let header = [words(&[0, 0, id]), vec![0; 68]].concat();
    boxed(
        b"trak",
        &[
            full(b"tkhd", &header),
            boxed(b"mdia", &media.concat()),
            boxed(b"udta", &boxed(b"\xA9xyz", PLACE)),
        ]
        .concat(),
    )
}

fn video_entry() -> Vec<u8> {
    // Lengths of one byte.
    boxed(b"hvc1", &[vec![0; 78], boxed(b"hvcC", &[0; 23])].concat())
}

/// Two frames, and between them the data of a second track and of nobody.
fn film(second: &[u8; 4]) -> Vec<u8> {
    let start = boxed(b"ftyp", b"qt  \0\0\0\0qt  ");
    let at = u32::try_from(start.len()).unwrap() + 8;
    let data = [
        &b"\x07frame 1"[..],
        PLACE,
        b"\x07frame 2",
        PLACE,
        b"rest",
        PLACE,
    ]
    .concat();
    let keys = [
        &b"com.apple.quicktime.make"[..],
        b"com.apple.quicktime.location.ISO6709",
        b"com.apple.quicktime.content.identifier",
    ];
    let names: Vec<u8> = keys.iter().flat_map(|key| boxed(b"mdta", key)).collect();
    let values = [b"Apple", PLACE, b"8C7A-ID"];
    let list: Vec<u8> = (1_u32..)
        .zip(values)
        .flat_map(|(n, value)| {
            let value = boxed(b"data", &[&[0, 0, 0, 1, 0, 0, 0, 0], value].concat());
            boxed(&n.to_be_bytes(), &value)
        })
        .collect();
    let film = boxed(
        b"moov",
        &[
            full(b"mvhd", &[1; 96]),
            track(1, b"vide", &video_entry(), &[(at, 8), (at + 26, 8)]),
            track(2, second, &boxed(b"gpmd", &[0; 8]), &[(at + 8, 18)]),
            boxed(
                b"meta",
                &[
                    full(b"hdlr", &[0; 20]),
                    full(b"keys", &[words(&[3]), names].concat()),
                    boxed(b"ilst", &list),
                ]
                .concat(),
            ),
            boxed(b"udta", &boxed(b"loci", PLACE)),
            boxed(b"new!", PLACE),
        ]
        .concat(),
    );
    [
        start,
        boxed(b"mdat", &data),
        film,
        boxed(b"uuid", &[&[1; 16][..], PLACE].concat()),
    ]
    .concat()
}

/// Exif with a place in the usual list, in a text, in a maker note and behind the end.
fn exif() -> Vec<u8> {
    let mut entries = Vec::new();
    let mut values = Vec::new();
    let table = 2 + 6 * 12 + 4;
    let mut entry = |tag: u16, kind: u16, value: &[u8]| {
        let count = u32::try_from(value.len()).unwrap();
        entries.extend([&tag.to_be_bytes()[..], &kind.to_be_bytes()].concat());
        entries.extend(count.to_be_bytes());
        let at = u32::try_from(8 + table + values.len()).unwrap();
        entries.extend(at.to_be_bytes());
        values.extend(value);
    };
    entry(0x010E, 2, PLACE);
    entry(0x010F, 2, b"Apple\0");
    entry(0x927C, 7, PLACE);
    entry(0xABCD, 7, PLACE);
    let gps = 8 + table + values.len() - 6 + 6;
    entries.extend([0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0]);
    entries.extend([0x88, 0x25, 0, 4, 0, 0, 0, 1]);
    entries.extend(u32::try_from(gps).unwrap().to_be_bytes());
    // An unknown kind of value does not save the place.
    let place = [
        &[0, 1, 0, 2, 0, 77, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0],
        PLACE,
    ]
    .concat();
    [
        &b"MM\0*\0\0\0\x08\0\x06"[..],
        &entries,
        &[0; 4],
        &values,
        &place,
    ]
    .concat()
}

fn segment(code: u8, body: &[&[u8]]) -> Vec<u8> {
    let body = body.concat();
    let length = u16::try_from(body.len() + 2).unwrap();
    [&[0xFF, code][..], &length.to_be_bytes(), &body].concat()
}

const XMP: &str = r#"<?xpacket begin="" id="1"?><x:xmpmeta xmlns:x="adobe:ns:meta/">
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about=""
 xmlns:p="http://ns.adobe.com/photoshop/1.0/" xmlns:tiff="http://ns.adobe.com/tiff/1.0/"
 xmlns:g="http://ns.adobe.com/hdr-gain-map/1.0/" p:City="+48.1374+011.5755/" tiff:Make='Apple'>
<g:GainMapMax><rdf:Seq><rdf:li>1.5</rdf:li></rdf:Seq></g:GainMapMax><!-- +48.1374+011.5755/ -->
<p:Place xmlns:p="http://ns.adobe.com/photoshop/1.0/"><rdf:Alt><rdf:li>+48.1374+011.5755/</rdf:li>
</rdf:Alt><tiff:Model>+48.1374+011.5755/</tiff:Model></p:Place>
</rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end="w"?>"#;

fn jpeg() -> Vec<u8> {
    [
        vec![0xFF, 0xD8],
        segment(0xE0, &[b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0AMPF"]),
        segment(0xE1, &[b"Exif\0\0", &exif()]),
        segment(0xE1, &[b"http://ns.adobe.com/xap/1.0/\0", XMP.as_bytes()]),
        segment(0xED, &[b"Photoshop 3.0\08BIM", PLACE]),
        segment(0xE2, &[b"ICC_PROFILE\0\x01\x01colours"]),
        segment(0xE5, &[PLACE]),
        segment(0xFE, &[PLACE]),
        segment(0xDA, &[&[0; 10]]),
        b"pixels\xFF\0more\xFF\xD0more".to_vec(),
        vec![0xFF, 0xD9],
    ]
    .concat()
}

fn png() -> Vec<u8> {
    let chunk = |kind: &[u8; 4], body: &[u8]| {
        let length = u32::try_from(body.len()).unwrap().to_be_bytes();
        // The checksum is not checked here.
        [&length[..], kind, body, &[0; 4]].concat()
    };
    [
        b"\x89PNG\r\n\x1A\n".to_vec(),
        chunk(b"IHDR", &[1; 13]),
        chunk(b"tEXt", PLACE),
        chunk(b"eXIf", &exif()),
        chunk(b"IDAT", b"pixels"),
        chunk(b"IEND", b""),
        PLACE.to_vec(),
    ]
    .concat()
}

fn gif() -> Vec<u8> {
    let block = |bytes: &[u8]| [&[u8::try_from(bytes.len()).unwrap()], bytes].concat();
    [
        b"GIF89a\x01\0\x01\0\0\0\0".to_vec(),
        [&b"\x21\xFE"[..], &block(PLACE), &[0]].concat(),
        [
            &b"\x21\xFF"[..],
            &block(b"XMP DataXMP"),
            &block(PLACE),
            &[0],
        ]
        .concat(),
        [
            &b"\x2C\0\0\0\0\x01\0\x01\0\0\x02"[..],
            &block(b"pixels"),
            &[0],
        ]
        .concat(),
        b"\x3B".to_vec(),
        PLACE.to_vec(),
    ]
    .concat()
}

fn webp() -> Vec<u8> {
    let chunk = |kind: &[u8; 4], body: &[u8]| {
        let length = u32::try_from(body.len()).unwrap().to_le_bytes();
        let padding = vec![0; body.len() % 2];
        [&kind[..], &length, body, &padding].concat()
    };
    let body = [
        b"WEBP".to_vec(),
        chunk(b"VP8L", b"pixels"),
        chunk(b"EXIF", &exif()),
        chunk(b"XMP ", XMP.as_bytes()),
        chunk(b"new!", PLACE),
    ]
    .concat();
    let length = u32::try_from(body.len()).unwrap().to_le_bytes();
    [b"RIFF", &length[..], &body, PLACE].concat()
}

fn heic() -> Vec<u8> {
    let start = boxed(b"ftyp", b"heic\0\0\0\0mif1");
    let inner = exif();
    let items = [
        (b"hvc1", &b"pixels"[..]),
        (b"Exif", &inner),
        (b"uri ", PLACE),
    ];
    let content: Vec<Vec<u8>> = items
        .iter()
        .map(|(kind, body)| {
            let skip: &[u8] = if *kind == b"Exif" { &[0; 4] } else { b"" };
            [skip, body].concat()
        })
        .collect();
    let build = |data: usize| {
        let mut places = vec![0x44, 0x00, 0, 3];
        let mut list = vec![0, 3];
        let mut at = data;
        for (n, (kind, _)) in items.iter().enumerate() {
            let id = u8::try_from(n + 1).unwrap();
            let length = content[n].len();
            places.extend([0, id, 0, 0, 0, 1]);
            places.extend(words(&[
                u32::try_from(at).unwrap(),
                u32::try_from(length).unwrap(),
            ]));
            at += length;
            let entry = [&[2, 0, 0, 0, 0, id, 0, 0][..], *kind, PLACE, b"\0"].concat();
            list.extend(boxed(b"infe", &entry));
        }
        let properties = [full(b"ispe", &[1; 8]), full(b"udes", PLACE)].concat();
        let links = [0, 0, 0, 1, 0, 1, 2, 0x81, 0x02];
        full(
            b"meta",
            &[
                full(b"hdlr", b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0"),
                full(b"pitm", &[0, 1]),
                full(b"iinf", &list),
                full(b"iloc", &places),
                boxed(
                    b"iprp",
                    &[boxed(b"ipco", &properties), full(b"ipma", &links)].concat(),
                ),
                boxed(b"new!", PLACE),
            ]
            .concat(),
        )
    };
    let data = start.len() + build(0).len() + 8;
    let content = [content.concat(), PLACE.to_vec()].concat();
    [start, build(data), boxed(b"mdat", &content)].concat()
}

fn motion_photo() -> Vec<u8> {
    [jpeg(), film(b"meta"), b"SEFT ".to_vec(), PLACE.to_vec()].concat()
}

fn all() -> Vec<(&'static str, Vec<u8>)> {
    vec![
        ("tiff", exif_file()),
        ("jpeg", jpeg()),
        ("png", png()),
        ("gif", gif()),
        ("webp", webp()),
        ("heic", heic()),
        ("motion photo", motion_photo()),
        ("telemetry", film(b"meta")),
        ("camm", film(b"camm")),
        ("subtitles", film(b"text")),
    ]
}

/// A whole file with unknown notes of a camera is not understood, so it has none here.
fn exif_file() -> Vec<u8> {
    let mut file = exif();
    let note = memchr::memmem::find(&file, &[0x92, 0x7C]).unwrap();
    file[note..note + 2].copy_from_slice(&[0xAB, 0xCC]);
    file
}

#[test]
fn no_place_is_left_in_any_format() {
    for (name, file) in all() {
        let shared = shared(&file);
        assert!(has(&file, PLACE) && !has(&shared, PLACE), "{name}");
        assert_eq!(shared.len(), file.len());
        assert!(!has(&shared, &[0x88, 0x25, 0, 4]), "{name}");
        let mut erased = file.clone();
        let to_erase = find_to_erase(&mut source(&file)).unwrap();
        to_erase.edits.apply(0, &mut erased).unwrap();
        assert!(!has(&erased, PLACE), "{name}");
        let again = search(&erased);
        assert!(again.is_clean && again.edits.is_empty(), "{name}");
        for kept in [&b"pixels"[..], b"frame 1", b"frame 2", b"Apple", b"8C7A-ID"] {
            assert_eq!(has(&file, kept), has(&shared, kept), "{name} {kept:?}");
        }
    }
    let shared = shared(&jpeg());
    for kept in [
        "AMPF",
        "ICC_PROFILE\0\x01\x01colours",
        "GainMapMax><rdf:Seq><rdf:li>1.5<",
    ] {
        assert!(has(&shared, kept.as_bytes()), "{kept}");
    }
    // The list has only the entries that stay, sorted and without a gap.
    assert!(has(&shared, b"MM\0*\0\0\0\x08\0\x02\x01\x0F"));
}

#[test]
fn tables_of_a_hidden_track_tell_nothing() {
    let file = film(b"meta");
    let shared = shared(&file);
    for left in [&b"gpmd"[..], b"loci", b"location"] {
        assert!(has(&file, left) && !has(&shared, left));
    }
    assert_eq!(memchr::memmem::find_iter(&shared, b"trak").count(), 1);
    assert_eq!(memchr::memmem::find_iter(&shared, b"stco").count(), 1);
}

#[test]
fn what_is_not_understood_must_not_be_shared() {
    let film = film(b"meta");
    let changed = |from: &[u8], to: &[u8]| {
        let at = memchr::memmem::find(&film, from).unwrap();
        let mut file = film.clone();
        file[at..at + to.len()].copy_from_slice(to);
        file
    };
    let mut raw = exif();
    raw.extend(PLACE);
    let fragmented = [film.clone(), boxed(b"moof", PLACE)].concat();
    for file in [
        b"\x1A\x45\xDF\xA3 matroska".to_vec(),
        b"RIFF\0\0\0\0AVI LIST".to_vec(),
        PLACE.to_vec(),
        Vec::new(),
        // A camera's own format with secret notes.
        raw,
        fragmented,
        film[..film.len() - 60].to_vec(),
        changed(b"stco\0\0\0\0\0\0\0\x02", b"stco\0\0\0\0\0\0\0\x03"),
        changed(b"stbl", b"stbx"),
        jpeg()[..300].to_vec(),
    ] {
        let found = search(&file);
        assert!(!found.is_clean && found.edits.is_empty() && found.removed.is_empty());
    }
}

#[test]
fn stored_removals_are_checked() {
    let file = film(b"meta");
    let good = search(&file).removed;
    assert_eq!(good.tables.len(), 1);
    let mut shared = file.clone();
    search(&file).edits.apply(0, &mut shared).unwrap();
    let len = file.len() as u64;
    let refused = |change: &dyn Fn(&mut Removed)| {
        let mut removed = good.clone();
        change(&mut removed);
        assert!(removed.restore(&mut source(&shared)).is_err());
    };
    refused(&|removed| removed.key = None);
    refused(&|removed| removed.ranges.reverse());
    refused(&|removed| removed.ranges.push(Span::new(len, len + 1)));
    refused(&|removed| removed.ranges[0].end = u64::MAX);
    refused(&|removed| removed.ranges[1].start = removed.ranges[0].start);
    refused(&|removed| removed.ranges = vec![Span::new(0, 1); MAX_RANGES + 1]);
    refused(&|removed| removed.tables[0].span = Span::new(0, 8));
    refused(&|removed| removed.tables[0].base = u64::MAX);
    refused(&|removed| removed.tables[0].span.start += 1);
    refused(&|removed| removed.patches[0].offset = u64::MAX - 1);
    refused(&|removed| removed.patches[0].offset = removed.ranges[0].start);
    refused(&|removed| {
        removed.patches[0].bytes = vec![0; MAX_PATCH_BYTES + 1];
    });
}

#[test]
fn every_place_in_the_file_has_its_own_part_of_the_key_stream() {
    let edits = Edits {
        patches: Vec::new(),
        covers: vec![Span::new(3, 200), Span::new(250, 300)],
        key: Some(Key::from_bytes([9; 32])),
    };
    let mut whole = [0; 320];
    edits.apply(0, &mut whole).unwrap();
    assert_eq!(whole[..3], [0; 3]);
    assert_eq!(whole[200..250], [0; 50]);
    for piece in [1, 7, 64, 100] {
        let mut parts = [0; 320];
        for (n, part) in parts.chunks_mut(piece).enumerate() {
            edits.apply((n * piece) as u64, part).unwrap();
        }
        assert_eq!(parts, whole);
    }
    // Beyond the end of the key stream nothing is reused, it fails.
    let far = 256 << 30;
    let edits = Edits {
        covers: vec![Span::new(far - 10, far + 10)],
        ..edits
    };
    assert!(edits.apply(far - 10, &mut [0; 20]).is_err());
}

/// Counts how much is read.
struct Counted<'a>(FileSource<Cursor<&'a [u8]>>, u64);

impl Source for Counted<'_> {
    fn len(&self) -> u64 {
        self.0.len()
    }

    fn read_at(&mut self, offset: u64, buffer: &mut [u8]) -> Result<()> {
        self.1 += buffer.len() as u64;
        self.0.read_at(offset, buffer)
    }
}

#[test]
fn a_file_cannot_ask_for_endless_work() {
    // Lists that overlap and point to each other.
    let mut tiff = b"II*\0\x08\0\0\0".to_vec();
    for n in 0..3000_u32 {
        tiff.extend([1, 0, 0x4A, 1, 13, 0, 0x90, 1, 0, 0]);
        tiff.extend(8_u32.to_le_bytes());
        tiff.extend((8 + n * 18).to_le_bytes());
    }
    let mut boxes = PLACE.to_vec();
    for _ in 0..20_000 {
        boxes = boxed(b"mpvd", &boxes);
        if boxes.len() > 100_000 {
            break;
        }
    }
    let boxes = [boxed(b"ftyp", b"heic"), boxes].concat();
    let many = [boxed(b"ftyp", b"heic"), boxed(b"free", b"").repeat(500_000)].concat();
    for file in [tiff, boxes, many] {
        let mut source = Counted(source(&file), 0);
        let found = find(&mut source, Key::from_bytes([0; 32])).unwrap();
        assert!(!found.is_clean);
        assert!(source.1 < 10_000_000, "{}", source.1);
    }
}

#[test]
fn a_picture_with_many_scans_is_clean_at_every_size() {
    for file in [
        &include_bytes!("../../tests/progressive/48.jpg")[..],
        include_bytes!("../../tests/progressive/320.jpg"),
        include_bytes!("../../tests/progressive/900.jpg"),
    ] {
        let mut source = Counted(source(file), 0);
        let found = find(&mut source, Key::from_bytes([0; 32])).unwrap();
        assert!(found.is_clean);
        assert!(source.1 < 2 * file.len() as u64 + 4096, "{}", source.1);
    }
}

/// Never update, only add.
#[test]
fn hiding_has_not_changed() {
    let stored: serde_json::Value =
        serde_json::from_str(include_str!("../../tests/vectors/v1-location.json")).unwrap();
    let bytes = |field: &str| hex::decode(stored[field].as_str().unwrap()).unwrap();
    let (original, shared) = (bytes("original"), bytes("shared"));
    let removed = Removed::from_bytes(&bytes("removed")).unwrap();
    assert_eq!(removed.to_bytes(), bytes("removed"));
    assert_eq!(removed.key.as_ref().unwrap().expose()[..], bytes("key"));
    let mut edits = removed.restore(&mut source(&shared)).unwrap();
    let mut back = shared.clone();
    edits.apply(0, &mut back).unwrap();
    assert_eq!(back, original);
    for patch in &mut edits.patches {
        let start = usize::try_from(patch.offset).unwrap();
        patch.bytes = shared[start..start + patch.bytes.len()].to_vec();
    }
    edits.apply(0, &mut back).unwrap();
    assert_eq!(back, shared);
    let mut far = [0; 16];
    let edits = Edits {
        covers: vec![Span::new(200 << 30, 201 << 30)],
        key: Some(Key::from_bytes([7; 32])),
        ..Edits::default()
    };
    edits.apply((200 << 30) + 5, &mut far).unwrap();
    assert_eq!(far[..], bytes("key_stream_at_214748364805"));
}

#[test]
fn a_source_can_stop_the_search() {
    struct Stopped;
    impl Source for Stopped {
        fn len(&self) -> u64 {
            1000
        }
        fn read_at(&mut self, _: u64, _: &mut [u8]) -> Result<()> {
            Err(ErrorKind::Interrupted.into())
        }
    }
    let stopped = find(&mut Stopped, Key::from_bytes([0; 32]));
    assert_eq!(stopped.err().unwrap().kind(), ErrorKind::Interrupted);
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(3000))]

    #[test]
    fn damaged_files_do_no_harm(
        which in 0..10_usize,
        flips in prop::collection::vec((any::<prop::sample::Index>(), any::<u8>()), 0..12),
        cut in prop::option::of(any::<prop::sample::Index>()),
    ) {
        let mut file = all().swap_remove(which).1;
        for (at, value) in flips {
            let at = at.index(file.len());
            file[at] = value;
        }
        if let Some(cut) = cut {
            file.truncate(cut.index(file.len()));
        }
        let mut counted = Counted(source(&file), 0);
        let found = find(&mut counted, Key::from_bytes([1; 32])).unwrap();
        prop_assert!(counted.1 < 5_000_000);
        let mut shared = file.clone();
        found.edits.apply(0, &mut shared).unwrap();
        prop_assert_eq!(shared.len(), file.len());
        let back = found.removed.restore(&mut source(&shared)).unwrap();
        back.apply(0, &mut shared).unwrap();
        prop_assert_eq!(shared, file);
    }

    #[test]
    fn stored_bytes_are_read_as_written_or_not_at_all(
        bytes in prop::collection::vec(any::<u8>(), 0..200),
        flip in (any::<prop::sample::Index>(), any::<u8>()),
        cut in any::<prop::sample::Index>(),
    ) {
        let _ = (Removed::from_bytes(&bytes), Edits::from_bytes(&bytes));
        let mut good = search(&film(b"meta")).removed.to_bytes();
        prop_assert!(Removed::from_bytes(&good[..cut.index(good.len())]).is_none());
        let at = flip.0.index(good.len());
        good[at] = flip.1;
        if let Some(removed) = Removed::from_bytes(&good) {
            let _ = removed.restore(&mut source(&film(b"meta")));
        }
    }

    #[test]
    fn stored_removals_do_no_harm(
        ranges in prop::collection::vec((0..2000_u64, 0..2000_u64), 0..5),
        table in (any::<u64>(), 0..2000_u64, 0..2000_u64),
    ) {
        let file = film(b"meta");
        let mut removed = search(&file).removed;
        removed.ranges = ranges.into_iter().map(|(a, b)| Span::new(a, b)).collect();
        removed.tables[0] = Table { base: table.0, span: Span::new(table.1, table.2) };
        if let Ok(edits) = removed.restore(&mut source(&file)) {
            edits.apply(0, &mut file.clone()).unwrap();
        }
    }
}

/// Every attached picture jumps over the others to the same data, which never ends.
#[test]
fn pictures_in_pictures_do_not_multiply_the_work() {
    let count = 100_u32;
    let offset = |n: u32| 2000 + n * 6;
    let list: Vec<u8> = (0..count)
        .flat_map(|n| words(&[0, 0, offset(n), 0]))
        .collect();
    let mut index = b"MPF\0MM\0*\0\0\0\x08\0\x01\xB0\x02\0\x07".to_vec();
    index.extend(words(&[count * 16, 26, 0]));
    index.extend(&list);
    let mut file = b"\xFF\xD8\xFF\xE2".to_vec();
    file.extend(u16::try_from(index.len() + 2).unwrap().to_be_bytes());
    file.extend(&index);
    file.extend(b"\xFF\xDA\0\x02\xFF\xD9");
    file.resize(10 + 2000, b' ');
    for n in 0..count {
        file.extend(b"\xFF\xD8\xFF\xEF");
        file.extend(u16::try_from((count - n) * 6 - 4).unwrap().to_be_bytes());
    }
    file.extend(b"\xFF\xDA\0\x02");
    file.resize(1 << 20, b' ');
    let mut counted = Counted(source(&file), 0);
    find(&mut counted, Key::from_bytes([7; 32])).unwrap();
    assert!(counted.1 < 6 * file.len() as u64, "{}", counted.1);
}

fn film_with(codec: &[u8; 4], units: [&[u8]; 3]) -> Vec<u8> {
    let start = boxed(b"ftyp", b"qt  \0\0\0\0qt  ");
    let samples = units.map(|unit| {
        let length = u32::try_from(unit.len()).unwrap();
        [&length.to_be_bytes()[..], unit].concat()
    });
    let mut at = u32::try_from(start.len()).unwrap() + 8;
    let places: Vec<(u32, u32)> = samples
        .iter()
        .map(|sample| {
            let length = u32::try_from(sample.len()).unwrap();
            at += length;
            (at - length, length)
        })
        .collect();
    let (entry, header) = match codec {
        b"avcC" => (b"avc1", vec![3; 7]),
        _ => (b"hvc1", [vec![3; 22], vec![0]].concat()),
    };
    let entry = boxed(entry, &[vec![0; 78], boxed(codec, &header)].concat());
    [
        start,
        boxed(b"mdat", &samples.concat()),
        boxed(
            b"moov",
            &[full(b"mvhd", &[1; 96]), track(1, b"vide", &entry, &places)].concat(),
        ),
    ]
    .concat()
}

#[test]
fn a_place_between_the_pictures_is_noticed() {
    let message = |id: &[u8], text: &[u8]| {
        let length = u8::try_from(id.len() + text.len()).unwrap();
        [&[5, length][..], id, text, &[0x80]].concat()
    };
    // Sony, Panasonic and Canon in AVCHD, and Tesla.
    let avchd = b"\x17\xEE\x8C\x60\xF8\x4D\x11\xD9\x8C\xD6\x08\0\x20\x0C\x9A\x66";
    let tesla = b"BBBi\x12\x34\x12\x34\x12\x34\x12\x34\x12\x34\x12\x34";
    let x264 = b"\xDC\x45\xE9\xBD\xE6\xD9\x48\xB7\x96\x2C\xD8\x20\xD9\x23\xEE\xEF";
    let h264 = |message: Vec<u8>| [vec![6], message].concat();
    let hevc = |message: Vec<u8>| [vec![39 << 1, 1], message].concat();
    let picture = [0x65, 1, 2, 3];
    let is_clean = |codec: &[u8; 4], unit: &[u8]| {
        search(&film_with(codec, [&picture, &picture, unit])).is_clean
    };
    assert!(is_clean(b"avcC", &picture));
    for (id, expected) in [(avchd, false), (tesla, false), (x264, true)] {
        assert_eq!(is_clean(b"avcC", &h264(message(id, b"MDPM"))), expected);
        assert_eq!(is_clean(b"hvcC", &hevc(message(id, b"MDPM"))), expected);
    }
    // Apple's encoder on some devices. With more than its single byte it could be a place.
    let apple = b"\x03\x87\xF4\x4E\xCD\x0A\x4B\xDC\xA1\x94\x3A\xC3\xD4\x9B\x17\x1F";
    for (text, expected) in [(&[0][..], true), (&[0, 0], false), (PLACE, false)] {
        assert_eq!(is_clean(b"avcC", &h264(message(apple, text))), expected);
        assert_eq!(is_clean(b"hvcC", &hevc(message(apple, text))), expected);
    }
    // Behind a harmless message, and one that claims to be longer than it is.
    let second = [&[1, 1, 0][..], &message(tesla, PLACE)].concat();
    assert!(!is_clean(b"avcC", &h264(second)));
    assert!(!is_clean(b"avcC", &[6, 1, 200, 0x80]));
    assert!(is_clean(b"avcC", &[6, 1, 1, 0, 0x80]));
    assert!(is_clean(b"avcC", &[6, 4, 4, 0xB5, 0, 0x3C, 1, 0x80]));
    assert!(!is_clean(b"avcC", &[6, 4, 4, 0xB5, 0, 0x99, 1, 0x80]));
}

fn film_of(entry: &[u8]) -> Vec<u8> {
    let start = boxed(b"ftyp", b"qt  \0\0\0\0qt  ");
    let at = u32::try_from(start.len()).unwrap() + 8;
    [
        start,
        boxed(b"mdat", b"picture"),
        boxed(
            b"moov",
            &[
                full(b"mvhd", &[1; 96]),
                track(1, b"vide", entry, &[(at, 7)]),
            ]
            .concat(),
        ),
    ]
    .concat()
}

#[test]
fn only_known_kinds_of_video_count_as_clean() {
    let is_clean = |kind: &[u8; 4], more: &[u8]| {
        search(&film_of(&boxed(kind, &[&[0; 78], more].concat()))).is_clean
    };
    for kind in [b"av01", b"vp09", b"apcn"] {
        assert!(is_clean(kind, &[]));
    }
    for kind in [b"jpeg", b"mjpa", b"mjpb", b"png ", b"tiff", b"dvcp"] {
        assert!(!is_clean(kind, &[]));
    }
    // Without its settings the additional data in the stream cannot be found.
    assert!(!is_clean(b"avc1", &[]));
    let esds = |object: u8| full(b"esds", &[3, 0x80, 25, 0, 1, 0, 4, 17, object, 0x11]);
    assert!(is_clean(b"mp4v", &esds(0x20)));
    assert!(!is_clean(b"mp4v", &esds(0x6C)));
    assert!(!is_clean(b"mp4v", &[]));
}

/// Its table of lengths claims far more pictures than any real film has.
#[test]
fn a_huge_table_is_not_loaded() {
    struct Watched(Vec<u8>, usize);
    impl Source for Watched {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_at(&mut self, offset: u64, bytes: &mut [u8]) -> Result<()> {
            self.1 = self.1.max(bytes.len());
            source(&self.0).read_at(offset, bytes)
        }
    }
    let count = 12_000_000_u32;
    let table = boxed(
        b"stbl",
        &[
            boxed(b"stsd", &[words(&[0, 1]), video_entry()].concat()),
            boxed(b"stts", &words(&[0, 0])),
            boxed(b"stsc", &words(&[0, 1, 1, count, 1])),
            boxed(
                b"stz2",
                &[words(&[0, 8, count]), vec![1; count as usize]].concat(),
            ),
            boxed(b"stco", &words(&[0, 1, 28])),
        ]
        .concat(),
    );
    let small = film(b"meta");
    let at = small.windows(4).position(|w| w == b"stbl").unwrap() - 4;
    let end = at + u32::from_be_bytes(small[at..at + 4].try_into().unwrap()) as usize;
    let more = u32::try_from(table.len() - (end - at)).unwrap();
    let mut file = [&small[..at], &table, &small[end..]].concat();
    for kind in [b"moov", b"trak", b"mdia", b"minf"] {
        let at = file.windows(4).position(|w| w == kind).unwrap() - 4;
        let old = u32::from_be_bytes(file[at..at + 4].try_into().unwrap());
        file[at..at + 4].copy_from_slice(&(old + more).to_be_bytes());
    }
    let mut file = Watched(file, 0);
    let found = find(&mut file, Key::from_bytes([0; 32])).unwrap();
    assert!(!found.is_clean);
    assert!(file.1 < 5_000_000);
}
