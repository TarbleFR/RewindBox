#!/usr/bin/env python3
"""ppmdiff.py A.ppm B.ppm [OUT.png]: differing pixels, bounding box, max delta; optional diff image."""
import struct, sys, zlib
def read_ppm(path):
    data = open(path, 'rb').read(); parts, i = [], 0
    while len(parts) < 4:
        while data[i:i+1].isspace(): i += 1
        j = i
        while not data[j:j+1].isspace(): j += 1
        parts.append(data[i:j]); i = j
    i += 1; w, h = int(parts[1]), int(parts[2])
    return w, h, data[i:i + w * h * 3]
def write_png(path, w, h, rgb):
    raw = b''.join(b'\x00' + rgb[y*w*3:(y+1)*w*3] for y in range(h))
    def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    open(path, 'wb').write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b''))
w, h, a = read_ppm(sys.argv[1]); w2, h2, b = read_ppm(sys.argv[2])
assert (w, h) == (w2, h2)
n = 0; maxd = 0; x0 = y0 = 10**9; x1 = y1 = -1
out = bytearray(len(a))
for i in range(w * h):
    pa, pb = a[3*i:3*i+3], b[3*i:3*i+3]
    if pa != pb:
        n += 1; d = max(abs(pa[k] - pb[k]) for k in range(3)); maxd = max(maxd, d)
        x, y = i % w, i // w; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        out[3*i:3*i+3] = bytes([255, 0, 255])
    else:
        g = sum(pa) // 6; out[3*i:3*i+3] = bytes([g, g, g])
print(f"diff_pixels={n} of {w*h} max_delta={maxd} bbox=({x0},{y0})-({x1},{y1})")
if len(sys.argv) > 3: write_png(sys.argv[3], w, h, bytes(out))
