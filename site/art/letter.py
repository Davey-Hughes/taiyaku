#!/usr/bin/env python3
"""Draws the English edition of the artwork from the Japanese one.

    python3 art/letter.py <out>.png

It takes the Japanese lettering out of the two balloons and writes the English in their
place, stroke by stroke, with the width, colour and uneven edge of the pen that lettered
the book. No pixel outside the balloons changes. README.md beside this file has the whole
command.
"""

import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

SOURCE = Path(__file__).with_name("shochan-1926-page-6.png")
SCALE = 4  # strokes are drawn this many times larger, then brought down

# `inside` holds a balloon's lettering and stays clear of its drawn outline. `lines` are
# centred on `middle`, and their letters are narrowed until the longest is `width` px. `lean`
# is how far, in px, the balloon moves right per px down.
BALLOONS = [
    {
        "inside": [[288.7,70.9],[392.4,70.9],[392.4,253.9],[288.7,253.9]],
        "middle": (340.5, 160),
        "lean": 0.0,
        "height": 31,
        "pitch": 50,
        "width": 93,
        "lines": ["WHAT A", "LOVELY", "PLACE!"],
    },
    {
        "inside": [[754.5,76],[854.4,76],[868.6,356.3],[763.5,360.8]],
        "middle": (809.5, 212),
        "lean": 0.045,
        "height": 34,
        "pitch": 58,
        "width": 93,
        "lines": ["HE'S", "LITTLE,", "BUT", "QUICK!"],
    },
]

PEN = 3.9  # px across
INK = np.array([88.0, 63.0, 52.0])
INK_MOTTLE = 11.0  # how far the ink's lightness wanders
STEP = 6.6  # px from the end of one letter to the start of the next, pen included
SPACE = 0.5  # px a space adds to that

# Each letter is its width in px and its strokes, in the order a hand makes them, as points
# from the top left (0, 0) to the bottom right (1, 1).
LETTERS = {
    "A": (13.5, [[(0.52, 0), (0.28, 0.5), (0, 1)], [(0.5, 0.02), (0.78, 0.52), (1, 0.98)], [(0.14, 0.74), (0.88, 0.69)]]),
    "B": (11, [[(0.04, 0), (0, 1)], [(-0.05, 0.05), (0.7, 0.03), (0.92, 0.22), (0.62, 0.43), (0.04, 0.5)], [(0.3, 0.47), (0.95, 0.6), (0.98, 0.82), (0.6, 0.98), (-0.06, 1)]]),
    "C": (11, [[(1, 0.16), (0.62, 0), (0.16, 0.2), (0, 0.56), (0.18, 0.9), (0.6, 1), (1, 0.87)]]),
    "E": (10, [[(0.05, 0), (0, 1)], [(0, 0.05), (1, 0)], [(0.02, 0.5), (0.85, 0.45)], [(-0.05, 1), (1.02, 0.95)]]),
    "H": (12, [[(0.05, 0.03), (0, 1)], [(1, 0), (0.95, 1)], [(0, 0.54), (0.98, 0.47)]]),
    "I": (1, [[(0.5, 0), (0.1, 1)]]),
    "K": (11.5, [[(0.04, 0), (0, 1)], [(1, 0.02), (0.5, 0.36), (0.06, 0.6)], [(0.34, 0.45), (0.68, 0.74), (1.04, 1)]]),
    "L": (10, [[(0.05, 0), (0, 0.97), (1, 0.93)]]),
    "O": (12, [[(0.55, 0), (0.12, 0.2), (0, 0.6), (0.2, 0.94), (0.58, 1), (0.96, 0.72), (0.98, 0.28), (0.45, 0.01)]]),
    "P": (11, [[(0.06, 0), (0, 1)], [(-0.04, 0.06), (0.72, 0.02), (1, 0.2), (0.8, 0.44), (0.05, 0.58)]]),
    "Q": (12.5, [[(0.55, 0), (0.12, 0.2), (0, 0.6), (0.2, 0.94), (0.58, 1), (0.96, 0.72), (0.98, 0.28), (0.45, 0.01)], [(0.58, 0.72), (1.08, 1.08)]]),
    "S": (10.5, [[(0.98, 0.1), (0.5, 0), (0.06, 0.2), (0.25, 0.43), (0.8, 0.57), (1, 0.8), (0.52, 1), (0, 0.9)]]),
    "T": (12.5, [[(0, 0.07), (1, 0)], [(0.54, 0.04), (0.46, 1)]]),
    "U": (11.5, [[(0.03, 0), (0, 0.64), (0.22, 0.95), (0.62, 0.98), (0.94, 0.7), (1, 0)]]),
    "V": (12.5, [[(0, 0), (0.25, 0.52), (0.48, 1)], [(1, 0), (0.74, 0.54), (0.48, 1)]]),
    "W": (19, [[(0, 0), (0.24, 1)], [(0.5, 0.3), (0.24, 0.98)], [(0.5, 0.3), (0.74, 1)], [(1, 0), (0.74, 0.98)]]),
    "Y": (12, [[(0, 0), (0.48, 0.5)], [(1, 0), (0.62, 0.45), (0.34, 1)]]),
    "!": (2, [[(0.6, 0), (0.4, 0.66)], [(0.3, 0.95), (0.5, 0.99)]]),
    "'": (2, [[(0.9, -0.02), (0.1, 0.2)]]),
    ",": (2, [[(0.9, 0.93), (0, 1.16)]]),
}


def blur(field, sigma):
    """A Gaussian blur of a 2-D array."""
    reach = int(np.ceil(3 * sigma))
    kernel = np.exp(-(np.arange(-reach, reach + 1) ** 2) / (2 * sigma**2))
    kernel /= kernel.sum()
    for axis in (0, 1):
        pad = [(reach, reach) if a == axis else (0, 0) for a in (0, 1)]
        field = np.apply_along_axis(np.convolve, axis, np.pad(field, pad, mode="edge"), kernel, "valid")
    return field


def noise(random, shape, sigma):
    """Smooth noise with a mean of 0 and a deviation of 1."""
    field = blur(random.standard_normal(shape), sigma)
    return (field - field.mean()) / field.std()


def curve(points, step=0.02):
    """Points along a smooth line through the given ones."""
    points = np.array(points, float)
    if len(points) == 2:
        return points[0] + np.arange(0, 1 + step, step)[:, None] * (points[1] - points[0])
    ends = np.vstack([2 * points[0] - points[1], points, 2 * points[-1] - points[-2]])
    t = np.arange(0, 1, step)[:, None]
    parts = [
        0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t**2 + (3 * b - a - 3 * c + d) * t**3)
        for a, b, c, d in zip(ends, ends[1:], ends[2:], ends[3:])
    ]
    return np.vstack([*parts, points[-1:]])


def write(random, draw, balloon, origin):
    """Draws a balloon's words with a blunt pen, no two letters quite alike."""
    height, pitch = balloon["height"], balloon["pitch"]
    top = balloon["middle"][1] - (pitch * (len(balloon["lines"]) - 1) + height) / 2
    natural = [[SPACE if c == " " else LETTERS[c][0] for c in line] for line in balloon["lines"]]
    narrow = min(1, *((balloon["width"] - PEN - STEP * (len(w) - 1)) / sum(w) for w in natural))
    for row, line in enumerate(balloon["lines"]):
        widths = [w * narrow for w in natural[row]]
        y = top + row * pitch
        x = balloon["middle"][0] - (sum(widths) + STEP * (len(line) - 1)) / 2
        for letter, width in zip(line, widths):
            if letter != " ":
                at = np.array([x, y]) + random.normal(0, [0.35, 0.9])
                size = np.array([width, height * random.uniform(0.96, 1.03)])
                slant = random.normal(0.02, 0.02)
                for stroke in LETTERS[letter][1]:
                    loose = [np.array(p) + random.normal(0, [0.025, 0.012]) for p in stroke]
                    path = curve(loose) * size + at
                    path[:, 0] += (at[1] + size[1] / 2 - path[:, 1]) * slant
                    path[:, 0] += (path[:, 1] - balloon["middle"][1]) * balloon["lean"]
                    along = np.linspace(0, 1, len(path))
                    # The pen lands heavily and lifts at the end of a stroke.
                    press = PEN / 2 * random.uniform(0.94, 1.08) * (1.06 - 0.16 * along)
                    for (px, py), r in zip((path - origin) * SCALE, press * SCALE):
                        nib = np.radians([22, 78, 112, 168, 202, 258, 292, 348])
                        draw.polygon([(px + r * np.cos(a), py + r * np.sin(a)) for a in nib], fill=255)
            x += width + STEP


def main(out):
    random = np.random.default_rng(1926)
    picture = np.asarray(Image.open(SOURCE).convert("RGB")).astype(float)
    for balloon in BALLOONS:
        inside = np.array(balloon["inside"])
        x0, y0 = np.floor(inside.min(0)).astype(int) - 2
        x1, y1 = np.ceil(inside.max(0)).astype(int) + 3
        area = picture[y0:y1, x0:x1]
        shape = area.shape[:2]

        mask = Image.new("L", (shape[1] * SCALE, shape[0] * SCALE))
        ImageDraw.Draw(mask).polygon([tuple(p) for p in (inside - [x0, y0]) * SCALE], fill=255)
        within = np.asarray(mask.resize(shape[::-1], Image.Resampling.BOX)) > 127

        # The paper is not one flat colour, so what covers the letters is averaged from the
        # clean paper near them, with the paper's own grain put back.
        light = area @ [0.299, 0.587, 0.114]
        paper = np.percentile(light[within], 75)
        stained = blur(((light < paper - 14) & within).astype(float), 1.4) > 0.03
        clean = (within & ~stained).astype(float)
        weight = blur(clean, 9) + 1e-9
        smooth = np.dstack([blur(area[..., c] * clean, 9) / weight for c in range(3)])
        grain = (area - smooth)[clean > 0].std(0)
        covered = smooth + noise(random, shape, 1.1)[..., None] * grain
        cover = blur((stained & within).astype(float), 0.7) * within
        area = area + (covered - area) * cover[..., None]

        sheet = Image.new("L", (shape[1] * SCALE, shape[0] * SCALE))
        write(random, ImageDraw.Draw(sheet), balloon, np.array([x0, y0]))
        strokes = np.asarray(sheet.resize(shape[::-1], Image.Resampling.BOX)) / 255
        # Ink spreads unevenly into the paper, and the print is a little soft.
        rough = blur(strokes, 0.8) + 0.07 * noise(random, shape, 1.2) * (strokes > 0)
        ink = blur(np.clip((rough - 0.3) / 0.45, 0, 1), 0.65) * within
        mottle = INK_MOTTLE * noise(random, shape, 1.8)[..., None]
        area = area + (INK + mottle - area) * (0.97 * ink)[..., None]
        picture[y0:y1, x0:x1] = area
    Image.fromarray(np.clip(picture.round(), 0, 255).astype("uint8")).save(out)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 art/letter.py <out>.png")
    main(sys.argv[1])
