#!/usr/bin/env python3
"""ppm2png.py IN.ppm OUT.png [scale_down]: P6 PPM to PNG with the standard library only."""
import struct, sys, zlib
def read_ppm(path):
    data = open(path, 'rb').read()
    parts, i = [], 0
    while len(parts) < 4:
        while data[i:i+1].isspace(): i += 1
        j = i
        while not data[j:j+1].isspace(): j += 1
        parts.append(data[i:j]); i = j
    i += 1
    w, h = int(parts[1]), int(parts[2])
    return w, h, data[i:i + w * h * 3]
def write_png(path, w, h, rgb):
    raw = b''.join(b'\x00' + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b'')
    open(path, 'wb').write(png)
w, h, rgb = read_ppm(sys.argv[1])
k = int(sys.argv[3]) if len(sys.argv) > 3 else 1
if k > 1:
    nw, nh = w // k, h // k
    rgb = b''.join(rgb[((y * k) * w + x * k) * 3:((y * k) * w + x * k) * 3 + 3] for y in range(nh) for x in range(nw))
    w, h = nw, nh
write_png(sys.argv[2], w, h, rgb)
