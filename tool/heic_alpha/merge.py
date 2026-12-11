# Joins a colour HEIF and an alpha HEIF (both MediaMuxer grids) into one
# HEIF whose alpha grid is a hidden auxiliary of the colour grid (Apple's
# layout). Study tool for IMG-19.
# Usage: python3 -I merge.py colour.heic alpha.heic merged.heic
import sys, struct
def boxes(b, off, end):
    while off + 8 <= end:
        size, typ = struct.unpack('>I4s', b[off:off+8]); hdr = 8
        if size == 1: size = struct.unpack('>Q', b[off+8:off+16])[0]; hdr = 16
        if size == 0: size = end - off
        yield typ, off+hdr, off+size
        off += size
def child(b, off, end, t):
    for typ, s, e in boxes(b, off, end):
        if typ == t: return s, e
def uint(b, p, n): return int.from_bytes(b[p:p+n], 'big') if n else 0
class Heif:
    def __init__(self, b):
        self.b = b
        ms, me = child(b, 0, len(b), b'meta'); ms += 4
        self.pitm = struct.unpack('>H', b[child(b, ms, me, b'pitm')[0]+4:][:2])[0]
        s, e = child(b, ms, me, b'iinf'); ver = b[s]; p = s + (6 if ver == 0 else 8)
        self.items = {}
        for t, bs, be in boxes(b, p, e):
            iid = struct.unpack('>H', b[bs+4:bs+6])[0]
            self.items[iid] = (b[bs+8:bs+12], b[bs+3] & 1)
        s, e = child(b, ms, me, b'iprp'); cs, ce = child(b, s, e, b'ipco')
        self.props = [b[ps-8:pe] for _, ps, pe in boxes(b, cs, ce)]
        ps, pe = child(b, s, e, b'ipma'); flags = uint(b, ps+1, 3); n = uint(b, ps+4, 4); p = ps + 8
        self.assoc = {}
        for _ in range(n):
            iid = uint(b, p, 2); p += 2; c = b[p]; p += 1; lst = []
            for _ in range(c):
                if flags & 1: v = uint(b, p, 2); p += 2; lst.append((v & 0x7fff, v >> 15))
                else: v = b[p]; p += 1; lst.append((v & 0x7f, v >> 7))
            self.assoc[iid] = lst
        s, e = child(b, ms, me, b'iref'); p = s + 4
        self.refs = [(t, uint(b, bs, 2), [uint(b, bs+4+2*i, 2) for i in range(uint(b, bs+2, 2))]) for t, bs, be in boxes(b, p, e)]
        r = child(b, ms, me, b'idat'); self.idat = b[r[0]:r[1]] if r else b''
        s, e = child(b, ms, me, b'iloc'); ver = b[s]; p = s + 4
        os_, ls = b[p] >> 4, b[p] & 15; bs_, is_ = b[p+1] >> 4, (b[p+1] & 15 if ver else 0); p += 2
        n = uint(b, p, 2 if ver < 2 else 4); p += 2 if ver < 2 else 4
        self.data = {}
        for _ in range(n):
            iid = uint(b, p, 2 if ver < 2 else 4); p += 2 if ver < 2 else 4
            method = 0
            if ver: method = uint(b, p, 2) & 15; p += 2
            p += 2; base = uint(b, p, bs_); p += bs_; ec = uint(b, p, 2); p += 2; chunk = b''
            for _ in range(ec):
                if ver and is_: p += is_
                o = uint(b, p, os_); p += os_; l = uint(b, p, ls); p += ls
                src = self.idat if method == 1 else b
                chunk += src[base+o:base+o+l]
            self.data[iid] = (method, chunk)
def box(t, payload): return struct.pack('>I4s', 8 + len(payload), t) + payload
def full(t, v, f, payload): return box(t, struct.pack('>I', (v << 24) | f) + payload)
c = Heif(open(sys.argv[1], 'rb').read()); a = Heif(open(sys.argv[2], 'rb').read())
SHIFT = 20000
items, assoc, refs, data = {}, {}, [], {}
props = list(c.props)
for iid, v in c.items.items(): items[iid] = v; data[iid] = c.data[iid]; assoc[iid] = c.assoc.get(iid, [])
refs += c.refs
base = len(props); props += a.props
auxc = len(props) + 1; props.append(full(b'auxC', 0, 0, b'urn:mpeg:hevc:2015:auxid:1\0'))
agrid = a.pitm + SHIFT
for iid, (t, hidden) in a.items.items():
    n = iid + SHIFT; items[n] = (t, 1); data[n] = a.data[iid]
    assoc[n] = [(i + base, ess) for i, ess in a.assoc.get(iid, [])]
assoc[agrid].append((auxc, 1))
refs += [(t, f + SHIFT, [x + SHIFT for x in to]) for t, f, to in a.refs]
refs.append((b'auxl', agrid, [c.pitm]))
# Build meta. Grid descriptors go to idat (method 1), coded data to mdat.
ftyp = box(b'ftyp', b'heic' + b'\0\0\0\0' + b'mif1heic')
hdlr = full(b'hdlr', 0, 0, b'\0'*4 + b'pict' + b'\0'*12 + b'\0')
pitm = full(b'pitm', 0, 0, struct.pack('>H', c.pitm))
iinf = full(b'iinf', 0, 0, struct.pack('>H', len(items)) + b''.join(
    full(b'infe', 2, h, struct.pack('>HH', i, 0) + t + b'\0') for i, (t, h) in sorted(items.items())))
iref = full(b'iref', 0, 0, b''.join(box(t, struct.pack('>HH', f, len(to)) + b''.join(struct.pack('>H', x) for x in to)) for t, f, to in refs))
ipco = box(b'ipco', b''.join(props))
ipma = full(b'ipma', 0, 0, struct.pack('>I', len(assoc)) + b''.join(
    struct.pack('>HB', i, len(l)) + bytes((ess << 7) | p for p, ess in l) for i, l in sorted(assoc.items())))
iprp = box(b'iprp', ipco + ipma)
idat_payload = b''; mdat_payload = b''; places = {}
for i in sorted(data):
    method, chunk = data[i]
    if method == 1: places[i] = (1, len(idat_payload), len(chunk)); idat_payload += chunk
    else: places[i] = (0, len(mdat_payload), len(chunk)); mdat_payload += chunk
def meta_for(mdat_start):
    ents = b''
    for i in sorted(places):
        m, o, l = places[i]
        off = o if m == 1 else mdat_start + o
        ents += struct.pack('>HH', i, m) + struct.pack('>H', 0) + struct.pack('>H', 1) + struct.pack('>II', off, l)
    iloc = full(b'iloc', 1, 0, bytes([0x44, 0x00]) + struct.pack('>H', len(places)) + ents)
    return full(b'meta', 0, 0, hdlr + pitm + iinf + iref + iprp + box(b'idat', idat_payload) + iloc)
meta = meta_for(0)
meta = meta_for(len(ftyp) + len(meta) + 8)
open(sys.argv[3], 'wb').write(ftyp + meta + box(b'mdat', mdat_payload))
