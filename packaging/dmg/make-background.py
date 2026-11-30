#!/usr/bin/env python3
"""Render the wysiwyg installer background.

Produces a 660x420 pt window background in two representations:

    background.png        1x  (660x420)
    background@2x.png     2x  (1320x840)
    background.tiff       HiDPI TIFF (both reps, what Finder actually loads)

Design notes
------------
Deep indigo picks up the app's dashboard chrome, two soft glows sit behind the
two icon slots so the app icon and the Applications folder both lift off the
background, and the arrow is the only saturated element on the page. Text is
kept to one line so the Finder's own icon labels stay the loudest thing in the
window.

Everything is drawn at 2x and downsampled, so run this again after changing
colours or spacing:

    python3 packaging/dmg/make-background.py
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

HERE = Path(__file__).resolve().parent

W, H = 660, 420          # points, matches the Finder window size in make-dmg.sh
S = 2                    # supersample factor
CW, CH = W * S, H * S

TOP = np.array([38, 34, 86], dtype=np.float64) / 255
BOTTOM = np.array([12, 11, 32], dtype=np.float64) / 255

ARROW_Y = 195            # icon centres line up on this row
ARROW_X0, ARROW_X1 = 255, 414
CYAN = np.array([70, 200, 246], dtype=np.float64) / 255
BLUE = np.array([92, 122, 250], dtype=np.float64) / 255
CAPTION = (205, 200, 232)


def base_gradient() -> np.ndarray:
    y = np.linspace(0.0, 1.0, CH)[:, None]
    x = np.linspace(0.0, 1.0, CW)[None, :]
    t = np.clip(0.82 * y + 0.18 * x, 0.0, 1.0)
    return TOP[None, None, :] * (1 - t[..., None]) + BOTTOM[None, None, :] * t[..., None]


def add_glow(img: np.ndarray, centre: tuple[float, float], radius: float,
             colour: np.ndarray, strength: float) -> np.ndarray:
    yy, xx = np.mgrid[0:CH, 0:CW]
    d = np.hypot(xx - centre[0], yy - centre[1]) / radius
    return img + (np.exp(-d * d * 2.2) * strength)[..., None] * colour


def arrow_mask() -> Image.Image:
    mask = Image.new("L", (CW, CH), 0)
    d = ImageDraw.Draw(mask)
    y = ARROW_Y * S
    d.rounded_rectangle(
        [ARROW_X0 * S, y - 6 * S, 392 * S, y + 6 * S],
        radius=6 * S, fill=255,
    )
    d.polygon(
        [(386 * S, y - 23 * S), (386 * S, y + 23 * S), (ARROW_X1 * S, y)],
        fill=255,
    )
    return mask.filter(ImageFilter.GaussianBlur(0.8 * S))


def arrow_colour() -> np.ndarray:
    x = np.linspace(0.0, 1.0, CW)[None, :, None]
    row = CYAN[None, None, :] * (1 - x) + BLUE[None, None, :] * x
    return np.repeat(row, CH, axis=0)


def font(size_pt: int, weight: str) -> ImageFont.FreeTypeFont:
    f = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", int(size_pt * S))
    try:
        f.set_variation_by_name(weight)
    except Exception:
        pass
    return f


def draw_tracked(draw: ImageDraw.ImageDraw, xy: tuple[float, float], text: str,
                 f: ImageFont.FreeTypeFont, tracking: float, fill) -> None:
    x, y = xy
    for ch in text:
        draw.text((x, y), ch, font=f, fill=fill)
        x += f.getlength(ch) + tracking * S


def render() -> Image.Image:
    img = base_gradient()
    img = add_glow(img, (170 * S, ARROW_Y * S), 190 * S, np.array([60, 170, 240]) / 255, 0.11)
    img = add_glow(img, (490 * S, ARROW_Y * S), 190 * S, np.array([120, 100, 250]) / 255, 0.10)

    # Vignette: darken the corners so the eye stays on the middle row.
    yy, xx = np.mgrid[0:CH, 0:CW]
    r = np.hypot((xx - CW / 2) / (CW / 2), (yy - CH / 2) / (CH / 2)) / 1.414
    img *= (1 - 0.30 * r ** 2)[..., None]

    # Faint grain keeps the large gradient from banding on 8-bit displays.
    rng = np.random.default_rng(7)
    img += rng.normal(0.0, 0.7 / 255, (CH, CW, 1))

    img = Image.fromarray((np.clip(img, 0, 1) * 255).astype(np.uint8), "RGB").convert("RGBA")

    mask = arrow_mask()

    rgb = Image.fromarray((np.clip(arrow_colour() * 255, 0, 255)).astype(np.uint8), "RGB")

    glow_layer = Image.new("RGBA", (CW, CH), (0, 0, 0, 0))
    glow_layer.paste(rgb, (0, 0), mask.filter(ImageFilter.GaussianBlur(6 * S)).point(lambda v: int(v * 0.38)))
    img = Image.alpha_composite(img, glow_layer)

    arrow_layer = Image.new("RGBA", (CW, CH), (0, 0, 0, 0))
    arrow_layer.paste(rgb, (0, 0), mask.point(lambda v: int(v * 0.96)))
    img = Image.alpha_composite(img, arrow_layer)

    draw = ImageDraw.Draw(img)
    f = font(11, "Semibold")
    text = "DRAG TO APPLICATIONS"
    tracking = 1.6
    width = sum(f.getlength(c) for c in text) + tracking * S * (len(text) - 1)
    draw_tracked(draw, ((CW - width) / 2, 316 * S), text, f, tracking, (*CAPTION, 165))

    return img


def main() -> int:
    art = render()
    one = art.convert("RGB").resize((W, H), Image.LANCZOS)
    two = art.convert("RGB")

    p1 = HERE / "background.png"
    p2 = HERE / "background@2x.png"
    one.save(p1)
    two.save(p2)

    tiff = HERE / "background.tiff"
    try:
        subprocess.run(
            ["tiffutil", "-cathidpicheck", str(p1), str(p2), "-out", str(tiff)],
            check=True, capture_output=True,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        print(f"tiffutil failed ({exc}); writing a plain 2x TIFF instead", file=sys.stderr)
        two.save(tiff, compression="tiff_lzw")

    for p in (p1, p2, tiff):
        print(f"{p.relative_to(HERE.parent.parent)}  {p.stat().st_size / 1024:.0f} KB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
