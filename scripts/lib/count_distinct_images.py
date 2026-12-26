#!/usr/bin/env python3
"""Counts how many different pictures a series of screenshots shows, for a check
that something on screen moves, or stands still.

Two images show the same picture when fewer than MIN_PIXELS pixels differ by
more than TOLERANCE in red, green or blue. So noise and a slight shift of the
background do not count as movement, and a changed bar of the menu bar icon
does. An image is compared with the first example of each picture found so far.
Images of different sizes are different pictures.

Usage: count_distinct_images.py <png>...
Prints distinct=N images=M. Exits 0, or 2 on a usage error or an image that
cannot be read, so a missing screenshot never counts as standing still.
"""

import struct
import sys
import zlib

MIN_PIXELS = 8
TOLERANCE = 40


def read_png(data):
    """(width, height, RGB bytes) of a PNG as `screencapture` writes it: RGB or
    RGBA, 8 or 16 bits, not interlaced. Transparent pixels are laid on white."""
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    pos, header, packed = 8, None, b""
    while pos < len(data):
        size, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + size]
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            packed += body
        pos += size + 12
    if header is None:
        raise ValueError("no header")
    width, height, depth, colour, _, _, interlaced = header
    if depth not in (8, 16) or colour not in (2, 6) or interlaced:
        raise ValueError(f"unsupported PNG (depth {depth}, colour type {colour}, interlaced {interlaced})")
    sample = depth // 8
    pixel = (3 if colour == 2 else 4) * sample
    stride = width * pixel
    raw = zlib.decompress(packed)
    if len(raw) != height * (stride + 1):
        raise ValueError("incomplete image data")
    rgb = bytearray()
    above = bytearray(stride)
    for y in range(height):
        start = y * (stride + 1)
        line = unfilter(raw[start], bytearray(raw[start + 1:start + 1 + stride]), above, pixel)
        for x in range(0, stride, pixel):
            alpha = 255 if colour == 2 else line[x + 3 * sample]
            for c in range(3):
                rgb.append((line[x + c * sample] * alpha + 255 * (255 - alpha)) // 255)
        above = line
    return width, height, bytes(rgb)


def unfilter(kind, line, above, pixel):
    if kind > 4:
        raise ValueError(f"unknown filter {kind}")
    for i in range(len(line) if kind else 0):
        left = line[i - pixel] if i >= pixel else 0
        up = above[i]
        if kind == 1:
            guess = left
        elif kind == 2:
            guess = up
        elif kind == 3:
            guess = (left + up) // 2
        else:
            corner = above[i - pixel] if i >= pixel else 0
            estimate = left + up - corner
            guess = min((left, up, corner), key=lambda near: abs(estimate - near))
        line[i] = (line[i] + guess) & 255
    return line


def same_picture(a, b):
    if a[:2] != b[:2]:
        return False
    differing = sum(
        max(abs(a[2][i + c] - b[2][i + c]) for c in range(3)) > TOLERANCE
        for i in range(0, len(a[2]), 3)
    )
    return differing < MIN_PIXELS


def count(pictures):
    examples = []
    for picture in pictures:
        if not any(same_picture(example, picture) for example in examples):
            examples.append(picture)
    return len(examples)


def main(paths):
    if not paths:
        print("usage: count_distinct_images.py <png>...", file=sys.stderr)
        return 2
    pictures = []
    for path in paths:
        try:
            with open(path, "rb") as file:
                pictures.append(read_png(file.read()))
        except (OSError, ValueError, struct.error, zlib.error) as error:
            print(f"could not read {path}: {error}", file=sys.stderr)
            return 2
    print(f"distinct={count(pictures)} images={len(pictures)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
