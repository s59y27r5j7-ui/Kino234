#!/usr/bin/env python3
"""Generate the 1024x1024 Noir app icon PNG at build time.

Why this exists: the repo is pushed through a text-only channel
(push-files rejects non-UTF-8 files), so icon-1024.png cannot live
in the repository. This script is plain text, is wired into
project.yml as an XcodeGen preBuildScript, and regenerates the PNG
into Assets.xcassets/AppIcon.appiconset/ (and SplashIcon.imageset,
same script, same image) before actool runs.

Pure standard library only (zlib + struct): CI macOS runners have
python3 but not necessarily Pillow, so the PNG is encoded by hand
and the artwork is rasterized with signed-distance-field math
(analytic anti-aliasing from the SDF: coverage = clamp(0.5 - d)).

Design (Noir): full-bleed violet (#6A00F4, top-left) to
magenta/pink (#FF1493, bottom-right) diagonal gradient; two
overlapping translucent white rounded-rect film cards (back card
upper-right, front card lower-left) with sprocket holes punched
through to the gradient along both edges of each card; a large
white play triangle with rounded corners centered on top.

Idempotent: output bytes are deterministic; the file is only
rewritten when its content would change. Never blocks the build:
on any failure it falls back to a solid-color placeholder PNG and
still exits 0.
"""

import math
import os
import struct
import sys
import zlib

SIZE = 1024


# ---------------------------------------------------------------- PNG encode

def _chunk(tag, data):
    chunk = struct.pack(">I", len(data)) + tag + data
    chunk += struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    return chunk


def encode_png(width, height, rows):
    """rows: list of bytearray, each width*3 bytes of RGB."""
    raw = b"".join(b"\x00" + bytes(row) for row in rows)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)  # 8-bit RGB
    return (
        b"\x89PNG\r\n\x1a\n"
        + _chunk(b"IHDR", ihdr)
        + _chunk(b"IDAT", zlib.compress(raw, 6))
        + _chunk(b"IEND", b"")
    )


def placeholder_png():
    row = bytearray(bytes((106, 0, 244)) * SIZE)
    return encode_png(SIZE, SIZE, [row] * SIZE)


# ------------------------------------------------------------------- artwork

VIOLET = (106, 0, 244)    # #6A00F4
MAGENTA = (255, 20, 147)  # #FF1493

# Film cards: (x0, y0, x1, y1, corner_radius, base_alpha).
# Back card upper-right, front card lower-left; they overlap in
# the middle where the play triangle sits.
BACK_CARD = (365.0, 148.0, 937.0, 738.0, 38.0, 0.30)
FRONT_CARD = (88.0, 305.0, 662.0, 888.0, 38.0, 0.36)

# Sprocket holes along both vertical edges of each card.
HOLE_W = 56.0        # hole width
HOLE_H = 42.0        # hole height
HOLE_RADIUS = 9.0
HOLE_INSET = 27.0    # card edge -> hole edge
HOLE_TOP = 24.0      # card top -> first hole top
HOLE_PITCH = 70.0    # vertical pitch between hole centers

# Play triangle vertices (optically centered, nudged right),
# corners rounded by expanding its SDF.
TRIANGLE = ((386.0, 340.0), (386.0, 696.0), (702.0, 518.0))
TRIANGLE_ROUND = 28.0


def _gradient_table():
    """Diagonal gradient color for every x+y sum (0..2*SIZE-2).

    Smoothstep easing keeps the violet and magenta ends rich and
    moves the blend through the middle, like the reference.
    """
    table = []
    span = 2.0 * (SIZE - 1)
    for total in range(2 * SIZE - 1):
        t = total / span
        t = t * t * (3.0 - 2.0 * t)
        table.append((
            int(VIOLET[0] + (MAGENTA[0] - VIOLET[0]) * t),
            int(VIOLET[1] + (MAGENTA[1] - VIOLET[1]) * t),
            int(VIOLET[2] + (MAGENTA[2] - VIOLET[2]) * t),
        ))
    return table


def _rounded_rect_sdf(x, y, x0, y0, x1, y1, radius):
    """Signed distance to a rounded rect (negative inside)."""
    cx = (x0 + x1) * 0.5
    cy = (y0 + y1) * 0.5
    qx = abs(x - cx) - ((x1 - x0) * 0.5 - radius)
    qy = abs(y - cy) - ((y1 - y0) * 0.5 - radius)
    ax = qx if qx > 0.0 else 0.0
    ay = qy if qy > 0.0 else 0.0
    return math.hypot(ax, ay) + min(qx if qx > qy else qy, 0.0) - radius


def _hole_sdf(x, y, card):
    """SDF to the nearest sprocket hole of a card, or None when
    (x, y) is nowhere near a hole column/row band."""
    x0, y0, x1, y1 = card[0], card[1], card[2], card[3]
    # Hole column centers near the left and right card edges.
    left_cx = x0 + HOLE_INSET + HOLE_W * 0.5
    right_cx = x1 - HOLE_INSET - HOLE_W * 0.5
    if abs(x - left_cx) <= abs(x - right_cx):
        hole_cx = left_cx
    else:
        hole_cx = right_cx
    if abs(x - hole_cx) > HOLE_W * 0.5 + 2.0:
        return None
    first_cy = y0 + HOLE_TOP + HOLE_H * 0.5
    last_cy = y1 - HOLE_TOP - HOLE_H * 0.5
    if y < first_cy - HOLE_H * 0.5 - 2.0 or y > last_cy + HOLE_H * 0.5 + 2.0:
        return None
    # Nearest hole row center on the pitch grid, clamped to the
    # rows that fit inside the card.
    row = round((y - first_cy) / HOLE_PITCH)
    max_row = int((last_cy - first_cy) / HOLE_PITCH)
    if row < 0:
        row = 0
    elif row > max_row:
        row = max_row
    hole_cy = first_cy + row * HOLE_PITCH
    qx = abs(x - hole_cx) - (HOLE_W * 0.5 - HOLE_RADIUS)
    qy = abs(y - hole_cy) - (HOLE_H * 0.5 - HOLE_RADIUS)
    ax = qx if qx > 0.0 else 0.0
    ay = qy if qy > 0.0 else 0.0
    return math.hypot(ax, ay) + min(qx if qx > qy else qy, 0.0) - HOLE_RADIUS


def _segment_distance(px, py, ax, ay, bx, by):
    dx = bx - ax
    dy = by - ay
    length_sq = dx * dx + dy * dy
    t = ((px - ax) * dx + (py - ay) * dy) / length_sq
    t = 0.0 if t < 0.0 else (1.0 if t > 1.0 else t)
    return math.hypot(px - (ax + t * dx), py - (ay + t * dy))


def _triangle_sdf(x, y):
    (ax, ay), (bx, by), (cx, cy) = TRIANGLE
    # Sign from edge cross products (vertices are CCW here after
    # the y-down flip, so "inside" is all-same-sign either way).
    d1 = (x - bx) * (ay - by) - (ax - bx) * (y - by)
    d2 = (x - cx) * (by - cy) - (bx - cx) * (y - cy)
    d3 = (x - ax) * (cy - ay) - (cx - ax) * (y - ay)
    inside = (d1 >= 0 and d2 >= 0 and d3 >= 0) or (
        d1 <= 0 and d2 <= 0 and d3 <= 0)
    edge = min(
        _segment_distance(x, y, ax, ay, bx, by),
        _segment_distance(x, y, bx, by, cx, cy),
        _segment_distance(x, y, cx, cy, ax, ay),
    )
    return (-edge if inside else edge) - TRIANGLE_ROUND


def _blend(row, i, color, alpha):
    if alpha <= 0.0:
        return
    if alpha >= 1.0:
        row[i], row[i + 1], row[i + 2] = color
        return
    inv = 1.0 - alpha
    row[i] = int(row[i] * inv + color[0] * alpha)
    row[i + 1] = int(row[i + 1] * inv + color[1] * alpha)
    row[i + 2] = int(row[i + 2] * inv + color[2] * alpha)


def _draw_card(row, x, y, card, gradient):
    """One translucent film card: soft shadow, glass fill with a
    top-left sheen, border highlight, sprocket holes punched
    back toward the gradient."""
    x0, y0, x1, y1, radius, base_alpha = card
    if x < x0 - 48 or x > x1 + 48 or y < y0 - 16 or y > y1 + 64:
        return
    i = x * 3
    # Soft drop shadow, offset downward, dark violet.
    shadow_d = _rounded_rect_sdf(x, y - 10, x0, y0, x1, y1, radius)
    if shadow_d < 38.0:
        falloff = 1.0 - max(shadow_d, 0.0) / 38.0
        _blend(row, i, (46, 0, 96), falloff * falloff * 0.24)
    d = _rounded_rect_sdf(x, y, x0, y0, x1, y1, radius)
    coverage = 0.5 - d
    if coverage <= 0:
        return
    if coverage > 1.0:
        coverage = 1.0
    # Glass fill: brighter toward the top-left of the card.
    sheen = (1.0 - (y - y0) / (y1 - y0)) * 0.10 \
        + (1.0 - (x - x0) / (x1 - x0)) * 0.05
    _blend(row, i, (255, 255, 255), (base_alpha + sheen) * coverage)
    # Border highlight just inside the edge.
    if -3.0 < d < 0.5:
        edge_alpha = 0.42 * (1.0 - abs(d + 1.0) / 2.5)
        if edge_alpha > 0:
            _blend(row, i, (255, 255, 255), edge_alpha * coverage)
    # Sprocket holes: punch back to (slightly deepened) gradient
    # so they read as cut-outs showing the background through.
    hole_d = _hole_sdf(x, y, card)
    if hole_d is not None:
        hole_coverage = 0.5 - hole_d
        if hole_coverage > 0:
            if hole_coverage > 1.0:
                hole_coverage = 1.0
            deepened = (int(gradient[0] * 0.94),
                        int(gradient[1] * 0.94),
                        int(gradient[2] * 0.97))
            _blend(row, i, deepened, hole_coverage * 0.88)


def render():
    s = SIZE
    gradient = _gradient_table()
    rows = [bytearray(s * 3) for _ in range(s)]
    tri_x0 = min(p[0] for p in TRIANGLE) - TRIANGLE_ROUND - 40
    tri_x1 = max(p[0] for p in TRIANGLE) + TRIANGLE_ROUND + 40
    tri_y0 = min(p[1] for p in TRIANGLE) - TRIANGLE_ROUND - 40
    tri_y1 = max(p[1] for p in TRIANGLE) + TRIANGLE_ROUND + 56
    for y in range(s):
        row = rows[y]
        for x in range(s):
            i = x * 3
            bg = gradient[x + y]
            row[i], row[i + 1], row[i + 2] = bg
            _draw_card(row, x, y, BACK_CARD, bg)
            _draw_card(row, x, y, FRONT_CARD, bg)
            if tri_x0 <= x <= tri_x1 and tri_y0 <= y <= tri_y1:
                # Soft shadow under the triangle, then the
                # solid white rounded play triangle.
                shadow_d = _triangle_sdf(x, y - 10)
                if shadow_d < 28.0:
                    falloff = 1.0 - max(shadow_d, 0.0) / 28.0
                    _blend(row, i, (52, 0, 104),
                           falloff * falloff * 0.24)
                tri_coverage = 0.5 - _triangle_sdf(x, y)
                if tri_coverage > 0:
                    _blend(row, i, (255, 255, 255),
                           min(1.0, tri_coverage))
    return encode_png(s, s, rows)


# ---------------------------------------------------------------------- main

def main(argv):
    if len(argv) > 1:
        out = argv[1]
    else:
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        out = os.path.join(
            root,
            "AV115", "Assets.xcassets", "AppIcon.appiconset", "icon-1024.png",
        )
    try:
        data = render()
    except Exception as exc:  # never block the build
        print("generate_icon: render failed (%s), using placeholder" % exc)
        try:
            data = placeholder_png()
        except Exception:
            return 0
    try:
        parent = os.path.dirname(out)
        if parent:
            os.makedirs(parent, exist_ok=True)
        existing = None
        if os.path.exists(out):
            with open(out, "rb") as fh:
                existing = fh.read()
        if existing != data:  # idempotent: only rewrite on change
            with open(out, "wb") as fh:
                fh.write(data)
            print("generate_icon: wrote %s (%d bytes)" % (out, len(data)))
        else:
            print("generate_icon: %s already up to date" % out)
    except Exception as exc:
        print("generate_icon: write failed (%s), continuing" % exc)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
