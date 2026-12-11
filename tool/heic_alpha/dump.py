# Prints the box and item structure of a HEIF (IMG-19 study).
# Usage: python3 -I dump.py file.heic
import sys, struct
data = open(sys.argv[1], 'rb').read()
def boxes(b, off, end):
    while off + 8 <= end:
        size, typ = struct.unpack('>I4s', b[off:off+8]); hdr = 8
        if size == 1: size = struct.unpack('>Q', b[off+8:off+16])[0]; hdr = 16
        if size == 0: size = end - off
        yield typ.decode('latin1'), off, off+hdr, off+size
        off += size
def hvcc(b):
    prof = b[1] & 0x1f; chroma = b[16] & 3; bd_l = (b[17] & 7) + 8; bd_c = (b[18] & 7) + 8
    return f'profile={prof} chroma_format={chroma} luma_bits={bd_l} chroma_bits={bd_c}'
def walk(b, off, end, depth):
    for typ, s, body, e in boxes(b, off, end):
        info = ''
        if typ == 'meta': walk(b, body + 4, e, depth+1); print('  '*depth + 'meta'); continue
        if typ in ('iprp', 'ipco', 'dinf', 'moov'): print('  '*depth + typ); walk(b, body, e, depth+1); continue
        if typ == 'iinf':
            ver = b[body]; n = struct.unpack('>H' if ver == 0 else '>I', b[body+4:body+(6 if ver==0 else 8)])[0]
            print('  '*depth + f'iinf {n}'); walk(b, body + (6 if ver == 0 else 8), e, depth+1); continue
        if typ == 'infe':
            ver = b[body]; iid = struct.unpack('>H', b[body+4:body+6])[0]; t = b[body+8:body+12].decode()
            hidden = b[body+3] & 1
            info = f'id={iid} type={t} hidden={hidden}'
        if typ == 'iref':
            ver = b[body]; p = body + 4
            refs = []
            for t2, s2, b2, e2 in boxes(b, p, e):
                fr = struct.unpack('>H', b[b2:b2+2])[0]; n = struct.unpack('>H', b[b2+2:b2+4])[0]
                to = [struct.unpack('>H', b[b2+4+2*i:b2+6+2*i])[0] for i in range(n)]
                refs.append(f'{t2} {fr}->{to}')
            info = '; '.join(refs)
        if typ == 'hvcC': info = hvcc(b[body:e])
        if typ == 'ispe': info = 'x'.join(map(str, struct.unpack('>II', b[body+4:body+12])))
        if typ == 'auxC': info = b[body+4:e].split(b'\0')[0].decode()
        if typ == 'pixi': n = b[body+4]; info = 'bits=' + ','.join(str(x) for x in b[body+5:body+5+n])
        if typ == 'colr': info = b[body:body+4].decode('latin1')
        if typ == 'ipma':
            ver = b[body]; flags = int.from_bytes(b[body+1:body+4], 'big'); n = struct.unpack('>I', b[body+4:body+8])[0]; p = body + 8; out = []
            for _ in range(n):
                iid = struct.unpack('>H', b[p:p+2])[0]; p += 2; c = b[p]; p += 1; props = []
                for _ in range(c):
                    if flags & 1: v = struct.unpack('>H', b[p:p+2])[0]; p += 2; props.append((v & 0x7fff, v >> 15))
                    else: v = b[p]; p += 1; props.append((v & 0x7f, v >> 7))
                out.append(f'{iid}:{[x for x,_ in props]}')
            info = ' '.join(out)
        print('  '*depth + typ + ' ' + info)
walk(data, 0, len(data), 0)
