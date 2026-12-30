//! XMP is RDF in XML. Values stay only if their property is on a list, all others turn into
//! spaces. What cannot be read for certain disappears as a whole.

use std::collections::HashMap;

use super::{Parsed, Plan, Span, Stop};

const RDF: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
const META: &str = "adobe:ns:meta/";
const NOTE: &str = "http://ns.adobe.com/xmp/note/";
const TIFF: &str = "http://ns.adobe.com/tiff/1.0/";
const XMP: &str = "http://ns.adobe.com/xap/1.0/";
const CAMERA: &str = "http://ns.google.com/photos/1.0/camera/";
/// Larger blanks would not fit into the private part of the metadata.
const MAX_BLANK: usize = 6 << 10;

/// Brightness beyond the normal range, depth, panoramas and attached pictures.
const PICTURE_PARTS: [&str; 16] = [
    "http://ns.adobe.com/hdr-gain-map/1.0/",
    "http://ns.apple.com/HDRGainMap/1.0/",
    "http://ns.apple.com/HDRToneMap/1.0/",
    "http://ns.apple.com/depthData/1.0/",
    "http://ns.apple.com/depthBlurEffect/1.0/",
    "http://ns.apple.com/pixeldatainfo/1.0/",
    "http://ns.apple.com/portraitEffectsMatte/1.0/",
    "http://ns.apple.com/semanticSegmentationMatte/1.0/",
    "http://ns.google.com/photos/1.0/container/",
    "http://ns.google.com/photos/1.0/container/item/",
    "http://ns.google.com/photos/1.0/depthmap/",
    "http://ns.google.com/photos/1.0/focus/",
    "http://ns.google.com/photos/1.0/image/",
    "http://ns.google.com/photos/1.0/audio/",
    "http://ns.google.com/photos/dd/1.0/device/",
    "http://ns.google.com/photos/1.0/panorama/",
];

fn is_allowed(uri: &str, name: &str, keeps_note: bool) -> bool {
    match uri {
        // Google puts the camera's position in space next to its picture parts.
        _ if name.contains("GPS") || name.contains("Pose") || name.contains("Location") => false,
        NOTE => keeps_note && name == "HasExtendedXMP",
        TIFF => ["Orientation", "Make", "Model", "ImageWidth", "ImageLength"].contains(&name),
        XMP => ["CreateDate", "ModifyDate", "CreatorTool"].contains(&name),
        CAMERA => name.starts_with("MotionPhoto") || name.starts_with("MicroVideo"),
        _ => PICTURE_PARTS.contains(&uri),
    }
}

/// The places to blank, or `None` if this is not XML as expected.
fn unwanted(text: &str, keeps_note: bool) -> Option<Vec<(usize, usize)>> {
    let mut found = Vec::new();
    let mut names: HashMap<&str, &str> = HashMap::new();
    // Per open element its name and whether text in it may stay.
    let mut open: Vec<(&str, Option<bool>)> = Vec::new();
    let mut at = 0;
    while let Some(rest) = text.get(at..).filter(|rest| !rest.is_empty()) {
        let length = rest.find('<').unwrap_or(rest.len());
        let is_kept = open.last().and_then(|(_, allowed)| *allowed) == Some(true);
        let body = rest.get(..length)?;
        if !is_kept && !body.trim_matches(['\0', '\u{FEFF}']).trim().is_empty() {
            found.push((at, at + length));
        }
        at += length;
        let Some(tag) = text.get(at..).filter(|rest| !rest.is_empty()) else {
            break;
        };
        if let Some(inner) = tag.strip_prefix("<!--") {
            let length = inner.find("-->")?;
            found.push((at + 4, at + 4 + length));
            at += length + 7;
            continue;
        }
        if let Some(inner) = tag.strip_prefix("<?") {
            let length = inner.find("?>")?;
            let is_plain =
                inner.starts_with("xpacket ") && length < 80 || inner.starts_with("xml ");
            if !is_plain {
                return None;
            }
            at += length + 4;
            continue;
        }
        if let Some(inner) = tag.strip_prefix("</") {
            let length = inner.find('>')?;
            if open.pop()?.0 != inner.get(..length)?.trim_end() {
                return None;
            }
            at += length + 3;
            continue;
        }
        let element = Element::parse(text, at)?;
        at = element.end;
        for (name, value) in &element.attributes {
            if let Some(prefix) = name.strip_prefix("xmlns:") {
                let uri = text.get(value.0..value.1)?;
                // Two meanings for one prefix are allowed in XML, but nobody writes that.
                if names.insert(prefix, uri).is_some_and(|known| known != uri) {
                    return None;
                }
            } else if *name == "xmlns" {
                return None;
            }
        }
        let resolve = |name: &str| -> Option<(String, String)> {
            let (prefix, local) = name.split_once(':')?;
            let uri = names.get(prefix)?;
            Some(((*uri).to_owned(), local.to_owned()))
        };
        let outer = open.last().and_then(|(_, allowed)| *allowed);
        let (uri, local) = resolve(element.name)?;
        let allowed = if uri == RDF || uri == META {
            outer
        } else {
            Some(outer != Some(false) && is_allowed(&uri, &local, keeps_note))
        };
        for (name, (from, to)) in &element.attributes {
            if name.starts_with("xmlns:") || *name == "xml:lang" && to - from <= 12 {
                continue;
            }
            let is_kept = if name.starts_with("xml:") {
                false
            } else {
                let (uri, local) = resolve(name)?;
                match uri.as_str() {
                    RDF if local == "parseType" => true,
                    RDF => allowed == Some(true),
                    META => true,
                    _ => allowed != Some(false) && is_allowed(&uri, &local, keeps_note),
                }
            };
            if !is_kept && to > from {
                found.push((*from, *to));
            }
        }
        if !element.is_empty {
            open.push((element.name, allowed));
            if open.len() > 64 {
                return None;
            }
        }
    }
    open.is_empty().then_some(found)
}

struct Element<'a> {
    name: &'a str,
    attributes: Vec<(&'a str, (usize, usize))>,
    is_empty: bool,
    end: usize,
}

impl<'a> Element<'a> {
    fn parse(text: &'a str, start: usize) -> Option<Self> {
        let skip = |mut at: usize| {
            while text.as_bytes().get(at).is_some_and(u8::is_ascii_whitespace) {
                at += 1;
            }
            at
        };
        let name_at = |at: usize| {
            let rest = text.get(at..)?;
            let is_end = |c: char| c.is_ascii_whitespace() || "=/><\"'&".contains(c);
            rest.get(..rest.find(is_end)?).filter(|n| !n.is_empty())
        };
        let name = name_at(start + 1)?;
        let mut at = start + 1 + name.len();
        let mut attributes = Vec::new();
        loop {
            at = skip(at);
            let rest = text.get(at..)?;
            if rest.starts_with('>') || rest.starts_with("/>") {
                let is_empty = rest.starts_with('/');
                return Some(Self {
                    name,
                    attributes,
                    is_empty,
                    end: at + 1 + usize::from(is_empty),
                });
            }
            let name = name_at(at)?;
            at = skip(at + name.len());
            text.get(at..)?.strip_prefix('=')?;
            at = skip(at + 1);
            let quote = text
                .get(at..)?
                .chars()
                .next()
                .filter(|c| "\"'".contains(*c))?;
            let from = at + 1;
            let to = from + text.get(from..)?.find(quote)?;
            attributes.push((name, (from, to)));
            at = to + 1;
        }
    }
}

impl Plan<'_> {
    /// `false` if the whole packet has to go, then nothing was changed.
    pub(super) fn xmp(&mut self, span: Span) -> Parsed<bool> {
        self.xmp_parts(&[span], true)
    }

    /// The packet may be spread over several places, in this order.
    pub(super) fn xmp_parts(&mut self, parts: &[Span], keeps_note: bool) -> Parsed<bool> {
        let mut bytes = Vec::new();
        for part in parts {
            bytes.extend(self.read(part.start, part.len())?);
            if bytes.len() as u64 > super::MAX_BLOCK {
                return Err(Stop::Unknown);
            }
        }
        let found = std::str::from_utf8(&bytes)
            .ok()
            .and_then(|text| unwanted(text, keeps_note));
        let Some(found) = found else {
            return Ok(false);
        };
        let blank: usize = found.iter().map(|(from, to)| to - from).sum();
        if blank > MAX_BLANK || found.len() > super::MAX_PATCHES / 2 {
            return Ok(false);
        }
        for (from, to) in found {
            let (from, to) = (from as u64, to as u64);
            let mut start = 0;
            for part in parts {
                let here = Span::new(from.max(start), to.min(start + part.len()));
                if !here.is_empty() {
                    let length = usize::try_from(here.len()).map_err(|_| Stop::Unknown)?;
                    self.patch(part.start + here.start - start, vec![b' '; length])?;
                }
                start += part.len();
            }
        }
        Ok(true)
    }
}
