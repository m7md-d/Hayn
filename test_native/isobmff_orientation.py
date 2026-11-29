#!/usr/bin/env python3
"""Print the orientation signals inside HEIF/AVIF files, independently of DarkLib.

For each file: the irot angle and imir axis in ipco (and whether ipma links
them to the primary item), and the Orientation tag of the EXIF item, if any.
Standard library only. Usage: isobmff_orientation.py <file>...
       isobmff_orientation.py set-irot <src> <dst> <0/90/180/270>
"""
import struct
import sys


def boxes(b, start, end):
    i = start
    while i + 8 <= end:
        size, typ = struct.unpack(">I4s", b[i:i + 8])
        hdr = 8
        if size == 1:
            size = struct.unpack(">Q", b[i + 8:i + 16])[0]
            hdr = 16
        elif size == 0:
            size = end - i
        if size < hdr or i + size > end:
            return
        yield typ.decode("latin1"), i + hdr, i + size
        i += size


def child(b, start, end, name, skip=0):
    for t, s, e in boxes(b, start + skip, end):
        if t == name:
            return s, e
    return None


def exif_orientation(tiff):
    if tiff[:2] == b"II":
        e = "<"
    elif tiff[:2] == b"MM":
        e = ">"
    else:
        return None
    ifd = struct.unpack(e + "I", tiff[4:8])[0]
    n = struct.unpack(e + "H", tiff[ifd:ifd + 2])[0]
    for k in range(n):
        o = ifd + 2 + 12 * k
        tag, _typ, _cnt = struct.unpack(e + "HHI", tiff[o:o + 8])
        if tag == 0x0112:
            return struct.unpack(e + "H", tiff[o + 8:o + 10])[0]
    return None


def inspect(path):
    b = open(path, "rb").read()
    meta = child(b, 0, len(b), "meta")
    if not meta:
        return "no meta box"
    ms, me = meta
    ms += 4  # full box
    out = {}
    pitm = child(b, ms, me, "pitm")
    primary = struct.unpack(">H", b[pitm[0] + 4:pitm[0] + 6])[0] if pitm else None
    iprp = child(b, ms, me, "iprp")
    props = []
    links = {}
    if iprp:
        ipco = child(b, iprp[0], iprp[1], "ipco")
        for t, s, e in boxes(b, ipco[0], ipco[1]):
            props.append((t, b[s:e]))
        ipma = child(b, iprp[0], iprp[1], "ipma")
        if ipma:
            s = ipma[0]
            ver, flags = b[s], int.from_bytes(b[s + 1:s + 4], "big")
            n = struct.unpack(">I", b[s + 4:s + 8])[0]
            p = s + 8
            for _ in range(n):
                if ver < 1:
                    item = struct.unpack(">H", b[p:p + 2])[0]
                    p += 2
                else:
                    item = struct.unpack(">I", b[p:p + 4])[0]
                    p += 4
                cnt = b[p]
                p += 1
                idx = []
                for _ in range(cnt):
                    if flags & 1:
                        v = struct.unpack(">H", b[p:p + 2])[0] & 0x7FFF
                        p += 2
                    else:
                        v = b[p] & 0x7F
                        p += 1
                    idx.append(v)
                links[item] = idx
    for i, (t, body) in enumerate(props, start=1):
        if t in ("irot", "imir"):
            linked = i in links.get(primary, [])
            val = (body[0] & 3) * 90 if t == "irot" else body[0] & 1
            out.setdefault(t, []).append(f"{val}{'' if linked else ' (not on primary)'}")
    # EXIF item: iinf → infe type 'Exif', then iloc extent.
    iinf = child(b, ms, me, "iinf")
    exif_id = None
    if iinf:
        ver = b[iinf[0]]
        skip = 4 + (2 if ver == 0 else 4)
        for t, s, e in boxes(b, iinf[0] + skip, iinf[1]):
            if t == "infe" and b[s] >= 2:
                iid = struct.unpack(">H", b[s + 4:s + 6])[0] if b[s] == 2 else struct.unpack(">I", b[s + 4:s + 8])[0]
                off = s + (8 if b[s] == 2 else 10)
                if b[off:off + 4] == b"Exif":
                    exif_id = iid
    if exif_id is not None:
        iloc = child(b, ms, me, "iloc")
        s = iloc[0]
        ver = b[s]
        os_, ls = b[s + 4] >> 4, b[s + 4] & 15
        bs, ix = b[s + 5] >> 4, (b[s + 5] & 15 if ver in (1, 2) else 0)
        p = s + 6
        cnt = struct.unpack(">H" if ver < 2 else ">I", b[p:p + (2 if ver < 2 else 4)])[0]
        p += 2 if ver < 2 else 4

        def rd(n):
            nonlocal p
            v = int.from_bytes(b[p:p + n], "big") if n else 0
            p += n
            return v

        for _ in range(cnt):
            iid = rd(2 if ver < 2 else 4)
            method = rd(2) & 15 if ver in (1, 2) else 0
            rd(2)  # data reference
            base = rd(bs)
            ext = rd(2)
            for _ in range(ext):
                if ix:
                    rd(ix)
                eo, el = rd(os_), rd(ls)
                if iid == exif_id and method == 0:
                    data = b[base + eo:base + eo + el]
                    tiff = data[4 + struct.unpack(">I", data[:4])[0]:]
                    out["exif"] = [str(exif_orientation(tiff))]
    return ", ".join(f"{k}={'/'.join(v)}" for k, v in out.items()) or "no orientation signal"


def set_irot(src, dst, angle):
    """Copy src to dst with its single irot property set to `angle` degrees.

    Only rewrites the existing irot payload byte (no box sizes change), so the
    file stays exactly the Apple-written container otherwise. Used to model a
    writer that stores the rotation both in irot and in EXIF, as Apple's own
    HEIC writer does.
    """
    b = bytearray(open(src, "rb").read())
    ms, me = child(b, 0, len(b), "meta")
    iprp = child(b, ms + 4, me, "iprp")
    ipco = child(b, iprp[0], iprp[1], "ipco")
    hits = [s for t, s, e in boxes(b, ipco[0], ipco[1]) if t == "irot"]
    if len(hits) != 1:
        sys.exit(f"{src}: expected one irot, found {len(hits)}")
    b[hits[0]] = (angle // 90) & 3
    open(dst, "wb").write(b)


if len(sys.argv) == 5 and sys.argv[1] == "set-irot":
    set_irot(sys.argv[2], sys.argv[3], int(sys.argv[4]))
else:
    for f in sys.argv[1:]:
        print(f"{f.rsplit('/', 1)[-1]}: {inspect(f)}")
