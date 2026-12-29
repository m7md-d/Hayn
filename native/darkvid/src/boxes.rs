//! A minimal ISOBMFF box tree for the movie header (`moov`) of an MP4/MOV.
//!
//! Only the boxes the lossless editor walks into are containers; every other
//! box keeps its payload bytes untouched, so a rewrite carries what it does not
//! understand (udta, meta, colr, dvcC, …) as it was.

use crate::error::{Error, Result};

/// Boxes whose payload is a plain list of child boxes.
const CONTAINERS: [&[u8; 4]; 6] = [b"moov", b"trak", b"edts", b"mdia", b"minf", b"stbl"];

/// A real file nests them at most moov > trak > mdia > minf > stbl; deeper
/// is a crafted header that would otherwise recurse until the stack ends.
const MAX_DEPTH: usize = 8;

/// Boxes in one parse. A phone video's header has some hundreds; each costs
/// a node on top of its bytes, so tiny boxes could cost several times the
/// header.
const MAX_NODES: usize = 1 << 20;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Node {
    pub typ: [u8; 4],
    pub body: Body,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Body {
    Data(Vec<u8>),
    Children(Vec<Node>),
}

/// (type, header length, total length) of the box at `pos`; a size of 0
/// runs to the end of `b`.
pub fn header(b: &[u8], pos: usize) -> Result<([u8; 4], usize, usize)> {
    let malformed = Error::Malformed("mp4 box header");
    let h = b.get(pos..pos + 8).ok_or(malformed.clone())?;
    let size32 = u32::from_be_bytes([h[0], h[1], h[2], h[3]]) as u64;
    let typ = [h[4], h[5], h[6], h[7]];
    let (hl, total) = match size32 {
        0 => (8, (b.len() - pos) as u64),
        1 => {
            let l = b.get(pos + 8..pos + 16).ok_or(malformed.clone())?;
            (16, u64::from_be_bytes(l.try_into().unwrap()))
        }
        n => (8, n),
    };
    if total < hl as u64 || total > (b.len() - pos) as u64 {
        return Err(malformed);
    }
    Ok((typ, hl, total as usize))
}

impl Node {
    pub fn data(typ: &[u8; 4], payload: Vec<u8>) -> Node {
        Node {
            typ: *typ,
            body: Body::Data(payload),
        }
    }

    pub fn container(typ: &[u8; 4], children: Vec<Node>) -> Node {
        Node {
            typ: *typ,
            body: Body::Children(children),
        }
    }

    /// Parses a sequence of boxes filling `b`.
    pub fn parse_all(b: &[u8]) -> Result<Vec<Node>> {
        Node::parse_seq(b, 0, &mut MAX_NODES.clone())
    }

    /// [`Node::parse_all`] at `depth`, spending boxes from `nodes`.
    fn parse_seq(b: &[u8], depth: usize, nodes: &mut usize) -> Result<Vec<Node>> {
        let mut out = Vec::new();
        let mut pos = 0;
        while pos < b.len() {
            // Some writers pad a container with zero bytes (a 4-byte 0
            // terminator in QuickTime udta); stop there.
            if b.len() - pos < 8 {
                if b[pos..].iter().all(|&x| x == 0) {
                    break;
                }
                return Err(Error::Malformed("mp4 trailing bytes"));
            }
            let (typ, hl, total) = header(b, pos)?;
            let payload = &b[pos + hl..pos + total];
            *nodes = nodes.checked_sub(1).ok_or(Error::TooLarge)?;
            out.push(Node::parse_one(&typ, payload, depth, nodes)?);
            pos += total;
        }
        Ok(out)
    }

    fn parse_one(typ: &[u8; 4], payload: &[u8], depth: usize, nodes: &mut usize) -> Result<Node> {
        if CONTAINERS.contains(&typ) {
            if depth >= MAX_DEPTH {
                return Err(Error::Malformed("mp4 boxes nested too deep"));
            }
            Ok(Node::container(
                typ,
                Node::parse_seq(payload, depth + 1, nodes)?,
            ))
        } else {
            Ok(Node::data(typ, payload.to_vec()))
        }
    }

    /// Parses one whole box (header included).
    pub fn parse_box(b: &[u8]) -> Result<Node> {
        let (typ, hl, total) = header(b, 0)?;
        Node::parse_one(&typ, &b[hl..total], 0, &mut (MAX_NODES - 1))
    }

    pub fn payload(&self) -> Option<&[u8]> {
        match &self.body {
            Body::Data(d) => Some(d),
            Body::Children(_) => None,
        }
    }

    pub fn payload_mut(&mut self) -> Option<&mut Vec<u8>> {
        match &mut self.body {
            Body::Data(d) => Some(d),
            Body::Children(_) => None,
        }
    }

    pub fn children(&self) -> &[Node] {
        match &self.body {
            Body::Children(c) => c,
            Body::Data(_) => &[],
        }
    }

    pub fn children_mut(&mut self) -> Option<&mut Vec<Node>> {
        match &mut self.body {
            Body::Children(c) => Some(c),
            Body::Data(_) => None,
        }
    }

    pub fn child(&self, typ: &[u8; 4]) -> Option<&Node> {
        self.children().iter().find(|n| &n.typ == typ)
    }

    pub fn child_mut(&mut self, typ: &[u8; 4]) -> Option<&mut Node> {
        self.children_mut()?.iter_mut().find(|n| &n.typ == typ)
    }

    /// The node at a path of child types (`[b"mdia", b"minf", b"stbl"]`).
    pub fn path(&self, path: &[&[u8; 4]]) -> Option<&Node> {
        path.iter().try_fold(self, |n, t| n.child(t))
    }

    pub fn path_mut(&mut self, path: &[&[u8; 4]]) -> Option<&mut Node> {
        let mut n = self;
        for t in path {
            n = n.child_mut(t)?;
        }
        Some(n)
    }

    fn payload_len(&self) -> u64 {
        match &self.body {
            Body::Data(d) => d.len() as u64,
            Body::Children(c) => c.iter().map(Node::size).sum(),
        }
    }

    /// Serialised size, header included.
    pub fn size(&self) -> u64 {
        let p = self.payload_len();
        if p + 8 > u32::MAX as u64 {
            p + 16
        } else {
            p + 8
        }
    }

    pub fn write(&self, out: &mut Vec<u8>) {
        let size = self.size();
        if size > u32::MAX as u64 {
            out.extend_from_slice(&1u32.to_be_bytes());
            out.extend_from_slice(&self.typ);
            out.extend_from_slice(&size.to_be_bytes());
        } else {
            out.extend_from_slice(&(size as u32).to_be_bytes());
            out.extend_from_slice(&self.typ);
        }
        match &self.body {
            Body::Data(d) => out.extend_from_slice(d),
            Body::Children(c) => c.iter().for_each(|n| n.write(out)),
        }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let mut v = Vec::with_capacity(self.size() as usize);
        self.write(&mut v);
        v
    }
}

/// Big-endian readers over a payload; `None` past the end.
pub fn u16_at(b: &[u8], o: usize) -> Option<u16> {
    Some(u16::from_be_bytes(b.get(o..o + 2)?.try_into().ok()?))
}

pub fn u32_at(b: &[u8], o: usize) -> Option<u32> {
    Some(u32::from_be_bytes(b.get(o..o + 4)?.try_into().ok()?))
}

pub fn u64_at(b: &[u8], o: usize) -> Option<u64> {
    Some(u64::from_be_bytes(b.get(o..o + 8)?.try_into().ok()?))
}

pub fn put_u16(b: &mut [u8], o: usize, v: u16) {
    b[o..o + 2].copy_from_slice(&v.to_be_bytes());
}

pub fn put_u32(b: &mut [u8], o: usize, v: u32) {
    b[o..o + 4].copy_from_slice(&v.to_be_bytes());
}

pub fn put_u64(b: &mut [u8], o: usize, v: u64) {
    b[o..o + 8].copy_from_slice(&v.to_be_bytes());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_nested_boxes() {
        let stbl = Node::container(b"stbl", vec![Node::data(b"stsz", vec![0; 12])]);
        let trak = Node::container(b"trak", vec![Node::data(b"tkhd", vec![1, 2, 3]), stbl]);
        let bytes = trak.to_bytes();
        assert_eq!(Node::parse_box(&bytes).unwrap(), trak);
        assert_eq!(bytes.len() as u64, trak.size());
    }

    #[test]
    fn rejects_a_box_past_the_end() {
        let mut b = Node::data(b"free", vec![0; 4]).to_bytes();
        b.truncate(10);
        assert!(Node::parse_box(&b).is_err());
    }

    // ── V1 (docs/perf-audit-handoff.md): depth and box count ────────────────

    /// `levels` containers, one inside the next, around one leaf.
    fn nested(levels: usize) -> Node {
        let mut node = Node::data(b"free", vec![]);
        for i in 0..levels {
            node = Node::container(CONTAINERS[i % CONTAINERS.len()], vec![node]);
        }
        node
    }

    #[test]
    fn container_depth_is_bounded() {
        let at_limit = nested(MAX_DEPTH);
        assert_eq!(Node::parse_box(&at_limit.to_bytes()).unwrap(), at_limit);
        assert_eq!(
            Node::parse_box(&nested(MAX_DEPTH + 1).to_bytes()),
            Err(Error::Malformed("mp4 boxes nested too deep"))
        );
        // Thousands of levels: refused, not a stack overflow.
        let deep: Vec<u8> = (0..20_000u32)
            .flat_map(|i| ((20_000 - i) * 8).to_be_bytes().into_iter().chain(*b"trak"))
            .collect();
        assert!(Node::parse_box(&deep).is_err());
    }

    #[test]
    fn box_count_is_bounded() {
        let leaves = |n: usize| -> Vec<u8> { [0, 0, 0, 8, b'f', b'r', b'e', b'e'].repeat(n) };
        assert_eq!(
            Node::parse_all(&leaves(MAX_NODES)).unwrap().len(),
            MAX_NODES
        );
        assert_eq!(
            Node::parse_all(&leaves(MAX_NODES + 1)),
            Err(Error::TooLarge)
        );
        // Inside a container too: the box itself counts.
        let mut moov = ((MAX_NODES * 8 + 8) as u32).to_be_bytes().to_vec();
        moov.extend_from_slice(b"moov");
        moov.extend_from_slice(&leaves(MAX_NODES));
        assert_eq!(Node::parse_box(&moov), Err(Error::TooLarge));
    }

    #[test]
    fn a_cut_header_is_refused() {
        let bytes = nested(5).to_bytes();
        for cut in [9, bytes.len() / 2, bytes.len() - 1] {
            assert!(Node::parse_box(&bytes[..cut]).is_err(), "cut at {cut}");
        }
    }
}
