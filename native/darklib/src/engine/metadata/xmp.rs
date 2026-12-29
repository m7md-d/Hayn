//! XMP property surgery — keep the HDR gain-map metadata, drop everything else.
//!
//! A privacy strip normally removes the whole XMP packet, which silently
//! downgrades an Ultra-HDR JPEG to SDR: the `hdrgm` parameters and the Google
//! `Container` directory that LOCATES the gain map live in XMP. Instead we filter
//! the packet to a strict ALLOWLIST — only the RDF scaffolding (`rdf`/`x`) and the
//! gain-map namespaces (`hdrgm`, `Container`, `Item`, and Apple's `apdi` and
//! `HDRGainMap`) survive; every other
//! property (`exif`/`tiff`/`dc`/`photoshop`/GPS/…) is dropped. Privacy-safe by
//! construction (anything not explicitly HDR is removed) and HDR-preserving.

use quick_xml::events::{BytesStart, Event};
use quick_xml::{Reader, Writer};

/// Namespaces kept: the RDF scaffolding plus the gain-map metadata.
const KEEP_PREFIXES: &[&[u8]] = &[
    b"rdf",
    b"x",
    b"hdrgm",
    b"Container",
    b"Item",
    b"apdi",
    b"HDRGainMap",
];
/// Of those, the ones whose presence means "this packet carries HDR".
const HDR_PREFIXES: &[&[u8]] = &[b"hdrgm", b"Container", b"Item", b"apdi", b"HDRGainMap"];

fn prefix_of(name: &[u8]) -> Option<&[u8]> {
    name.iter().position(|&c| c == b':').map(|i| &name[..i])
}

/// Keep a prefixed name only when its namespace is allow-listed; unprefixed
/// names could resolve under a default `xmlns="..."` carrying private fields.
fn keep_name(name: &[u8]) -> bool {
    prefix_of(name).is_some_and(|p| KEEP_PREFIXES.contains(&p))
}

fn is_hdr_name(name: &[u8]) -> bool {
    prefix_of(name).is_some_and(|p| HDR_PREFIXES.contains(&p))
}

/// Keep an attribute: `xmlns:<allowed>`/`xml:` machinery for allow-listed
/// namespaces, or a prefixed name in an allow-listed namespace. Default
/// `xmlns="..."` and unknown prefixes are dropped so privacy data cannot slip
/// through unprefixed.
/// The namespace each kept prefix must be bound to: a packet binding one to
/// another URI is not the gain-map metadata it looks like (Hayn IMG-43).
const KEEP_URIS: &[(&[u8], &[u8])] = &[
    (b"x", b"adobe:ns:meta/"),
    (b"rdf", b"http://www.w3.org/1999/02/22-rdf-syntax-ns#"),
    (b"hdrgm", b"http://ns.adobe.com/hdr-gain-map/1.0/"),
    (b"Container", b"http://ns.google.com/photos/1.0/container/"),
    (b"Item", b"http://ns.google.com/photos/1.0/container/item/"),
    (b"apdi", b"http://ns.apple.com/pixeldatainfo/1.0/"),
    (b"HDRGainMap", b"http://ns.apple.com/HDRGainMap/1.0/"),
];

/// False when `e` binds a kept prefix to a URI that is not its own.
fn bindings_ok(e: &BytesStart) -> bool {
    e.attributes().flatten().all(|a| {
        let Some(prefix) = a.key.as_ref().strip_prefix(b"xmlns:") else {
            return true;
        };
        KEEP_URIS
            .iter()
            .find(|(p, _)| *p == prefix)
            .is_none_or(|(_, uri)| a.value.as_ref() == *uri)
    })
}

fn keep_attr(key: &[u8]) -> bool {
    if key == b"xmlns" {
        return false;
    }
    if let Some(rest) = key.strip_prefix(b"xmlns:") {
        return KEEP_PREFIXES.contains(&rest);
    }
    key.starts_with(b"xml:") || keep_name(key)
}

/// Filter `packet` (the raw XMP XML) to the HDR allow-list. Returns the filtered
/// packet, or `None` when no gain-map metadata survived (the caller then drops
/// the XMP entirely — the non-HDR case). A parse error also yields `None` (fail
/// safe: drop rather than risk leaking privacy data).
pub fn strip_privacy_keeping_hdr(packet: &[u8]) -> Option<Vec<u8>> {
    filter(packet).map(|(kept, _)| kept)
}

/// Whether [`strip_privacy_keeping_hdr`] would take nothing from `packet`.
pub(crate) fn only_hdr(packet: &[u8]) -> bool {
    filter(packet).is_some_and(|(_, dropped)| !dropped)
}

/// The packet filtered, and whether anything went.
fn filter(packet: &[u8]) -> Option<(Vec<u8>, bool)> {
    let mut reader = Reader::from_reader(packet);
    let mut writer = Writer::new(Vec::new());
    let mut buf = Vec::new();
    let mut skip_depth = 0u32;
    let (mut kept_hdr, mut dropped) = (false, false);

    loop {
        match reader.read_event_into(&mut buf).ok()? {
            Event::Start(e) => {
                if !bindings_ok(&e) {
                    return None; // a forged binding: drop the packet
                }
                if skip_depth > 0 {
                    skip_depth += 1;
                } else if keep_name(e.name().as_ref()) {
                    let filtered = filter_start(&e, &mut kept_hdr, &mut dropped)?;
                    writer.write_event(Event::Start(filtered)).ok()?;
                } else {
                    dropped = true;
                    skip_depth = 1; // drop this element and its whole subtree
                }
            }
            Event::End(e) => {
                if skip_depth > 0 {
                    skip_depth -= 1;
                } else {
                    writer.write_event(Event::End(e)).ok()?;
                }
            }
            Event::Empty(e) => {
                if !bindings_ok(&e) {
                    return None;
                }
                if skip_depth == 0 && keep_name(e.name().as_ref()) {
                    let filtered = filter_start(&e, &mut kept_hdr, &mut dropped)?;
                    writer.write_event(Event::Empty(filtered)).ok()?;
                } else {
                    dropped = true;
                }
            }
            Event::Comment(_) => dropped = true, // comments can carry private text
            Event::Eof => break,
            other => {
                if skip_depth == 0 {
                    writer.write_event(other).ok()?;
                }
            }
        }
        buf.clear();
    }
    kept_hdr.then(|| (writer.into_inner(), dropped))
}

/// Rebuild a start tag keeping only allow-listed attributes. Flags `kept_hdr`
/// when the element or any kept attribute is a gain-map property, `dropped`
/// when an attribute went. The kept
/// attribute values (gain-map numbers, MIME types, namespace URIs, `rdf:about=""`)
/// carry no XML metacharacters, so writing them verbatim can't double-escape.
fn filter_start(
    e: &BytesStart,
    kept_hdr: &mut bool,
    dropped: &mut bool,
) -> Option<BytesStart<'static>> {
    if is_hdr_name(e.name().as_ref()) {
        *kept_hdr = true;
    }
    let mut out = BytesStart::new(String::from_utf8_lossy(e.name().as_ref()).into_owned());
    for attr in e.attributes() {
        let attr = attr.ok()?;
        let key = attr.key.as_ref();
        if keep_attr(key) {
            if is_hdr_name(key) {
                *kept_hdr = true;
            }
            let k = String::from_utf8_lossy(key).into_owned();
            let v = String::from_utf8_lossy(&attr.value).into_owned();
            out.push_attribute((k.as_str(), v.as_str()));
        } else {
            *dropped = true;
        }
    }
    Some(out)
}

/// XMP date/time properties by their usual prefix (the namespaces' common
/// prefixes; Hayn IMG-33).
const DATE_PROPS: &[&[u8]] = &[
    b"xmp:CreateDate",
    b"xmp:ModifyDate",
    b"xmp:MetadataDate",
    b"exif:DateTimeOriginal",
    b"exif:DateTimeDigitized",
    b"exif:GPSTimeStamp",
    b"exif:GPSDateStamp",
    b"exif:SubSecTimeOriginal",
    b"exif:SubSecTimeDigitized",
    b"exifEX:OffsetTime",
    b"exifEX:OffsetTimeOriginal",
    b"exifEX:OffsetTimeDigitized",
    b"tiff:DateTime",
    b"photoshop:DateCreated",
    b"photoshop:DateTime",
];

/// `packet` without its date and time properties, elements and attributes
/// both; everything else is written back as read (attribute values raw, so
/// nothing is escaped twice). `None` on a parse error: the caller must not
/// treat the dates as removed.
pub fn without_dates(packet: &[u8]) -> Option<Vec<u8>> {
    without_props(packet, &|name: &[u8]| DATE_PROPS.contains(&name))
}

/// Namespaces that describe a gain map stored next to the image: Adobe's
/// `hdrgm`, Google's `Container`/`Item` directory, Apple's `HDRGainMap`.
const GAIN_MAP_PREFIXES: &[&[u8]] = &[b"hdrgm", b"Container", b"Item", b"HDRGainMap"];

/// Whether `packet` names a gain map (a cheap byte search; the filter below
/// parses).
pub fn mentions_gain_map(packet: &[u8]) -> bool {
    GAIN_MAP_PREFIXES.iter().any(|p| {
        let mut n = p.to_vec();
        n.push(b':');
        packet.windows(n.len()).any(|w| w == n.as_slice())
    })
}

/// `packet` without the properties that describe a gain map, for an output
/// that carries no gain map image (Hayn IMG-34): readers would look for a
/// map that is not there. Everything else as read; `None` on a parse error.
pub fn without_gain_map(packet: &[u8]) -> Option<Vec<u8>> {
    without_props(packet, &|name: &[u8]| {
        // The properties and their namespace declarations both go.
        let ns = name.strip_prefix(b"xmlns:");
        ns.is_some_and(|p| GAIN_MAP_PREFIXES.contains(&p))
            || prefix_of(name).is_some_and(|p| GAIN_MAP_PREFIXES.contains(&p))
    })
}

/// Properties that describe the stored pixels (orientation and size), stale
/// on new pixels (Hayn IMG-37).
const PIXEL_PROPS: &[&[u8]] = &[
    b"tiff:Orientation",
    b"tiff:ImageWidth",
    b"tiff:ImageLength",
    b"exif:PixelXDimension",
    b"exif:PixelYDimension",
];

/// Whether `packet` holds any of [`PIXEL_PROPS`] (a byte search).
pub fn mentions_pixel_props(packet: &[u8]) -> bool {
    PIXEL_PROPS
        .iter()
        .any(|n| packet.windows(n.len()).any(|w| w == *n))
}

/// `packet` without orientation and size properties, for new (upright,
/// maybe resized) pixels, as EXIF gets orientation 1. `None` on a parse error.
pub fn without_pixel_props(packet: &[u8]) -> Option<Vec<u8>> {
    without_props(packet, &|name: &[u8]| PIXEL_PROPS.contains(&name))
}

/// `packet` without the size properties alone, for resized pixels that keep
/// their stored orientation. `None` on a parse error.
pub fn without_size_props(packet: &[u8]) -> Option<Vec<u8>> {
    without_props(packet, &|name: &[u8]| PIXEL_PROPS[1..].contains(&name))
}

/// Whether `packet` announces an appended Motion Photo / Micro Video.
pub fn mentions_motion_photo(packet: &[u8]) -> bool {
    [&b"GCamera:MotionPhoto"[..], b"GCamera:MicroVideo"]
        .iter()
        .any(|n| packet.windows(n.len()).any(|w| w == *n))
}

/// `packet` without the Google Camera properties that announce an appended
/// video, for a file whose video was dropped (Hayn IMG-41). `None` on a parse
/// error.
pub fn without_motion_photo(packet: &[u8]) -> Option<Vec<u8>> {
    without_props(packet, &|name: &[u8]| {
        name.starts_with(b"GCamera:MotionPhoto") || name.starts_with(b"GCamera:MicroVideo")
    })
}

/// `packet` without the elements (and their subtrees) and attributes whose
/// name `drop` matches; attribute values raw, so nothing is escaped twice.
fn without_props(packet: &[u8], drop: &dyn Fn(&[u8]) -> bool) -> Option<Vec<u8>> {
    let is_date = drop;
    let mut reader = Reader::from_reader(packet);
    let mut writer = Writer::new(Vec::new());
    let mut buf = Vec::new();
    let mut skip_depth = 0u32;
    let rebuild = |e: &BytesStart| -> Option<BytesStart<'static>> {
        let mut out = BytesStart::new(String::from_utf8_lossy(e.name().as_ref()).into_owned());
        for attr in e.attributes() {
            let attr = attr.ok()?;
            if !is_date(attr.key.as_ref()) {
                out.push_attribute(quick_xml::events::attributes::Attribute {
                    key: quick_xml::name::QName(attr.key.as_ref()),
                    value: attr.value.clone(),
                });
            }
        }
        Some(out.into_owned())
    };
    loop {
        match reader.read_event_into(&mut buf).ok()? {
            Event::Start(e) => {
                if skip_depth > 0 {
                    skip_depth += 1;
                } else if is_date(e.name().as_ref()) {
                    skip_depth = 1;
                } else {
                    writer.write_event(Event::Start(rebuild(&e)?)).ok()?;
                }
            }
            Event::End(e) => {
                if skip_depth > 0 {
                    skip_depth -= 1;
                } else {
                    writer.write_event(Event::End(e)).ok()?;
                }
            }
            Event::Empty(e) => {
                if skip_depth == 0 && !is_date(e.name().as_ref()) {
                    writer.write_event(Event::Empty(rebuild(&e)?)).ok()?;
                }
            }
            Event::Eof => break,
            other => {
                if skip_depth == 0 {
                    writer.write_event(other).ok()?;
                }
            }
        }
        buf.clear();
    }
    Some(writer.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn contains(hay: &[u8], needle: &[u8]) -> bool {
        hay.windows(needle.len()).any(|w| w == needle)
    }

    const HDR_XMP: &str = r#"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about=""
    xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"
    xmlns:Container="http://ns.google.com/photos/1.0/container/"
    xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
    xmlns:exif="http://ns.adobe.com/exif/1.0/"
    xmlns:tiff="http://ns.adobe.com/tiff/1.0/"
    hdrgm:Version="1.0"
    exif:GPSLatitude="12,34.56N"
    tiff:Make="SecretCam">
   <hdrgm:GainMapMax>3.5</hdrgm:GainMapMax>
   <Container:Directory><rdf:Seq><rdf:li Item:Length="9999" Item:Mime="image/jpeg"/></rdf:Seq></Container:Directory>
   <exif:UserComment>private-note</exif:UserComment>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"#;

    #[test]
    fn keeps_gainmap_drops_privacy() {
        let out = strip_privacy_keeping_hdr(HDR_XMP.as_bytes()).expect("HDR survives");
        // Gain-map metadata kept (values intact for the GContainer to stay valid).
        assert!(contains(&out, b"hdrgm:Version"), "hdrgm kept");
        assert!(contains(&out, b"GainMapMax") && contains(&out, b"3.5"));
        assert!(contains(&out, b"Container:Directory"));
        assert!(
            contains(&out, b"9999") && contains(&out, b"image/jpeg"),
            "GContainer intact"
        );
        // Every privacy trace gone — values, names AND the xmlns declarations.
        assert!(!contains(&out, b"GPSLatitude"));
        assert!(!contains(&out, b"SecretCam"));
        assert!(!contains(&out, b"private-note"));
        assert!(!contains(&out, b"exif"), "no exif namespace lingers");
        assert!(!contains(&out, b"tiff"), "no tiff namespace lingers");
        // Still well-formed XML (re-parses without error).
        let mut r = Reader::from_reader(out.as_slice());
        let mut b = Vec::new();
        loop {
            match r.read_event_into(&mut b).expect("valid XML") {
                Event::Eof => break,
                _ => b.clear(),
            }
        }
    }

    #[test]
    fn drops_xml_comments_and_default_xmlns() {
        let xmp = r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <!-- private GPS comment -->
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about=""
    xmlns="http://ns.adobe.com/exif/1.0/"
    xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"
    GPSLatitude="24.7136N"
    hdrgm:Version="1.0">
   <Make>HiddenCamera</Make>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>"#;
        let out = strip_privacy_keeping_hdr(xmp.as_bytes()).expect("HDR survives");
        assert!(contains(&out, b"hdrgm:Version"));
        assert!(!contains(&out, b"private GPS comment"));
        assert!(!contains(&out, b"GPSLatitude"));
        assert!(!contains(&out, b"HiddenCamera"));
        assert!(!contains(&out, b"xmlns=\"http://ns.adobe.com/exif/1.0/\""));
    }

    #[test]
    fn non_hdr_xmp_is_dropped() {
        let xmp = r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
   <dc:creator>Somebody</dc:creator>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>"#;
        assert!(
            strip_privacy_keeping_hdr(xmp.as_bytes()).is_none(),
            "no gain-map → drop the whole packet"
        );
    }

    #[test]
    fn malformed_is_dropped() {
        assert!(strip_privacy_keeping_hdr(b"<x:xmpmeta><unclosed").is_none());
    }
}
