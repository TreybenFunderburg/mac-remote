#!/usr/bin/env python3
"""Draws app.ico: a monitor with a red mouse pointer, for the tray and both exes.

Run from anywhere: python3 make-icon.py  (needs Pillow). Each size is drawn
on its own at 8x and scaled down, so the 16 px tray icon stays crisp. Sizes
under 256 are stored as 32-bit DIBs (what System.Drawing.Icon reads best),
256 as PNG.
"""
import io
import os
import struct

from PIL import Image, ImageDraw

SIZES = [16, 20, 24, 32, 40, 48, 64, 256]
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "app.ico")


def draw(size):
    k = 8
    S = size * k
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    u = S / 16.0  # one unit = one pixel of the 16 px icon

    # Monitor: dark bezel, bright blue screen, short stand.
    bezel = (48, 56, 74, 255)  # visible on dark and light taskbars
    d.rounded_rectangle([0.5 * u, 1.5 * u, 15.5 * u, 12.0 * u], radius=1.6 * u, fill=bezel)
    d.rounded_rectangle([1.6 * u, 2.6 * u, 14.4 * u, 10.9 * u], radius=0.6 * u, fill=(41, 152, 255, 255))
    d.rectangle([6.6 * u, 12.0 * u, 9.4 * u, 13.6 * u], fill=bezel)
    d.rounded_rectangle([4.2 * u, 13.4 * u, 11.8 * u, 15.0 * u], radius=0.6 * u, fill=bezel)

    # Red arrow pointer with a white outline, tip near the screen's center.
    tip = (6.2 * u, 4.0 * u)
    arrow = [
        (0.0, 0.0), (0.0, 9.0), (2.2, 7.0), (3.7, 10.3), (5.3, 9.6), (3.9, 6.4), (6.8, 6.4),
    ]
    scale = 0.95 * u
    pts = [(tip[0] + x * scale, tip[1] + y * scale) for x, y in arrow]
    d.polygon(pts, fill=(255, 255, 255, 255))
    # Inset the red fill so a white rim shows at every size.
    cx = sum(p[0] for p in pts) / len(pts)
    cy = sum(p[1] for p in pts) / len(pts)
    rim = 0.78 if size <= 20 else 0.8
    inner = [(cx + (x - cx) * rim, cy + (y - cy) * rim) for x, y in pts]
    d.polygon(inner, fill=(230, 30, 40, 255))
    return img.resize((size, size), Image.LANCZOS)


def dib(img):
    w, h = img.size
    px = img.load()
    header = struct.pack("<IiiHHIIiiII", 40, w, h * 2, 1, 32, 0, 0, 0, 0, 0, 0)
    xor = bytearray()
    for y in range(h - 1, -1, -1):
        for x in range(w):
            r, g, b, a = px[x, y]
            xor += bytes((b, g, r, a))
    stride = ((w + 31) // 32) * 4
    mask = bytearray()
    for y in range(h - 1, -1, -1):
        row = bytearray(stride)
        for x in range(w):
            if px[x, y][3] == 0:
                row[x // 8] |= 0x80 >> (x % 8)
        mask += row
    return header + bytes(xor) + bytes(mask)


def png(img):
    b = io.BytesIO()
    img.save(b, format="PNG")
    return b.getvalue()


def main():
    blobs = [(s, png(draw(s)) if s >= 256 else dib(draw(s))) for s in SIZES]
    out = bytearray(struct.pack("<HHH", 0, 1, len(blobs)))
    offset = 6 + 16 * len(blobs)
    for s, data in blobs:
        dim = 0 if s >= 256 else s
        out += struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(data), offset)
        offset += len(data)
    for _, data in blobs:
        out += data
    with open(OUT, "wb") as f:
        f.write(out)
    draw(256).save(os.path.join(os.path.dirname(OUT), "app-preview.png")) if os.environ.get("PREVIEW") else None
    print(f"wrote {OUT} ({len(out)} bytes, sizes {SIZES})")


if __name__ == "__main__":
    main()
