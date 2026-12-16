#!/usr/bin/env python3
"""Renders the app icon (AppIcon.icns) and the menu bar template icons.

    pip install pillow && python3 scripts/make-icons.py

Everything is drawn from simple geometry at high resolution and downsampled,
so the output is crisp at every size. Menu bar icons are *template* images:
black + alpha only, macOS tints them for light/dark menu bars.
"""
import math
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
OUT_MENU = ROOT / "Support" / "MenuBarIcons"
OUT_ICNS = ROOT / "Support" / "AppIcon.icns"


class Pen:
    """Draws in point units on a supersampled canvas."""

    def __init__(self, size_pt, scale):
        self.s = scale
        self.img = Image.new("RGBA", (round(size_pt * scale),) * 2, (0, 0, 0, 0))
        self.d = ImageDraw.Draw(self.img)

    def p(self, v):
        return v * self.s

    def rrect(self, x0, y0, x1, y1, r, fill=None, outline=None, width=0):
        self.d.rounded_rectangle(
            [self.p(x0), self.p(y0), self.p(x1), self.p(y1)], radius=self.p(r),
            fill=fill, outline=outline, width=round(self.p(width)) if width else 0)

    def circle(self, cx, cy, r, fill):
        self.d.ellipse([self.p(cx - r), self.p(cy - r), self.p(cx + r), self.p(cy + r)], fill=fill)

    def arc(self, cx, cy, r, start, end, width, fill):
        """Arc with round caps; angles in degrees, 0 = +x, clockwise (screen coords)."""
        box = [self.p(cx - r), self.p(cy - r), self.p(cx + r), self.p(cy + r)]
        self.d.arc(box, start, end, fill=fill, width=round(self.p(width)))
        for a in (start, end):
            rad = math.radians(a)
            # PIL draws the stroke inside the box: cap centre sits at r - width/2.
            rc = r - width / 2
            self.circle(cx + rc * math.cos(rad), cy + rc * math.sin(rad), width / 2, fill)

    def line(self, x0, y0, x1, y1, width, fill):
        self.d.line([self.p(x0), self.p(y0), self.p(x1), self.p(y1)], fill=fill, width=round(self.p(width)))
        self.circle(x0, y0, width / 2, fill)
        self.circle(x1, y1, width / 2, fill)


# ---------------------------------------------------------------- menu bar

INK = (0, 0, 0, 255)
FAINT = (0, 0, 0, 90)
STROKE = 1.5


def phone(pen, ink=INK):
    pen.rrect(2.5, 1.75, 9.5, 16.25, 2.0, outline=ink, width=STROKE)
    pen.rrect(4.9, 3.5, 7.1, 4.4, 0.45, fill=ink)  # dynamic island


def waves(pen, ink=INK):
    pen.arc(9.0, 9.0, 4.6, -42, 42, STROKE, ink)
    pen.arc(9.0, 9.0, 8.0, -40, 40, STROKE, ink)


def padlock(pen, ink=INK):
    pen.arc(14.0, 9.2, 2.85, 180, 360, 1.35, ink)
    pen.d.rectangle([pen.p(11.15), pen.p(9.2), pen.p(12.5), pen.p(10.4)], fill=ink)
    pen.d.rectangle([pen.p(15.5), pen.p(9.2), pen.p(16.85), pen.p(10.4)], fill=ink)
    pen.rrect(10.6, 10.2, 17.4, 16.25, 1.3, fill=ink)


def pause(pen, ink=INK):
    pen.line(12.75, 6.5, 12.75, 11.5, 1.6, ink)
    pen.line(15.75, 6.5, 15.75, 11.5, 1.6, ink)


def alert(pen, ink=INK):
    pen.line(14.0, 4.0, 14.0, 10.75, 1.7, ink)
    pen.circle(14.0, 14.4, 1.05, ink)


MENU_ICONS = {
    "near": lambda p: (phone(p), waves(p)),
    "away": lambda p: (phone(p), waves(p, FAINT)),
    "locked": lambda p: (phone(p), padlock(p)),
    "paused": lambda p: (phone(p), pause(p)),
    "warning": lambda p: (phone(p), alert(p)),
    "idle": lambda p: (phone(p, FAINT), waves(p, FAINT)),
}


def render_menu_icons():
    OUT_MENU.mkdir(parents=True, exist_ok=True)
    for name, draw in MENU_ICONS.items():
        pen = Pen(18, 64)
        draw(pen)
        for scale, suffix in ((1, ""), (2, "@2x")):
            px = 18 * scale
            pen.img.resize((px, px), Image.LANCZOS).save(OUT_MENU / f"menubar-{name}{suffix}.png")


# ---------------------------------------------------------------- app icon

def lerp(a, b, t):
    return tuple(round(a[i] + (b[i] - a[i]) * t) for i in range(len(a)))


def render_app_icon(size=1024):
    s = size / 1024
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))

    # macOS icon grid: 824 pt body centred in 1024, ~22.5 % corner radius.
    x0, y0, x1, y1 = 100 * s, 100 * s, 924 * s, 924 * s
    radius = 185 * s

    shadow = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([x0, y0 + 12 * s, x1, y1 + 12 * s], radius, fill=(0, 0, 0, 110))
    img = Image.alpha_composite(img, shadow.filter(ImageFilter.GaussianBlur(18 * s)))

    top, bottom = (92, 124, 255), (40, 38, 150)
    grad = Image.new("RGBA", img.size)
    gd = ImageDraw.Draw(grad)
    for y in range(size):
        t = min(max((y - y0) / (y1 - y0), 0), 1)
        gd.line([(0, y), (size, y)], fill=lerp(top, bottom, t) + (255,))
    mask = Image.new("L", img.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle([x0, y0, x1, y1], radius, fill=255)
    img.paste(grad, (0, 0), mask)

    # Soft top highlight.
    hl = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(hl).ellipse([x0 - 200 * s, y0 - 520 * s, x1 + 200 * s, y0 + 330 * s], fill=(255, 255, 255, 34))
    hl_mask = Image.new("L", img.size, 0)
    ImageDraw.Draw(hl_mask).rounded_rectangle([x0, y0, x1, y1], radius, fill=255)
    img.paste(hl, (0, 0), Image.composite(hl.getchannel("A"), Image.new("L", img.size, 0), hl_mask))

    # Glyph, drawn in an 18 pt space like the menu bar icon, scaled to ~560 px.
    glyph = Pen(18, 32 * s * (560 / 576) * 1.0 * 1)  # 18 pt -> ~560 px
    white = (255, 255, 255, 255)
    glyph.rrect(2.5, 1.75, 9.5, 16.25, 2.0, outline=white, width=1.25)
    glyph.rrect(4.9, 3.45, 7.1, 4.35, 0.45, fill=white)
    glyph.arc(9.0, 9.0, 4.6, -42, 42, 1.25, (255, 255, 255, 235))
    glyph.arc(9.0, 9.0, 8.0, -40, 40, 1.25, (255, 255, 255, 150))
    gx = round((size - glyph.img.width) / 2 + 20 * s)
    gy = round((size - glyph.img.height) / 2)
    img.alpha_composite(glyph.img, (gx, gy))

    # Lock badge, bottom right.
    bcx, bcy, br = 712 * s, 712 * s, 128 * s
    badge = Image.new("RGBA", img.size, (0, 0, 0, 0))
    bd = ImageDraw.Draw(badge)
    bd.ellipse([bcx - br, bcy - br + 8 * s, bcx + br, bcy + br + 8 * s], fill=(0, 0, 30, 90))
    badge = badge.filter(ImageFilter.GaussianBlur(10 * s))
    bd = ImageDraw.Draw(badge)
    bd.ellipse([bcx - br, bcy - br, bcx + br, bcy + br], fill=(255, 255, 255, 255))
    ink = bottom + (255,)
    sw = 22 * s
    bd.arc([bcx - 44 * s, bcy - 82 * s, bcx + 44 * s, bcy + 6 * s], 180, 360, fill=ink, width=round(sw))
    bd.rectangle([bcx - 44 * s, bcy - 38 * s, bcx - 44 * s + sw, bcy - 4 * s], fill=ink)
    bd.rectangle([bcx + 44 * s - sw, bcy - 38 * s, bcx + 44 * s, bcy - 4 * s], fill=ink)
    bd.rounded_rectangle([bcx - 66 * s, bcy - 10 * s, bcx + 66 * s, bcy + 74 * s], 16 * s, fill=ink)
    bd.ellipse([bcx - 11 * s, bcy + 18 * s, bcx + 11 * s, bcy + 40 * s], fill=(255, 255, 255, 255))
    img = Image.alpha_composite(img, badge)
    return img


def main():
    render_menu_icons()
    big = render_app_icon(1024)
    big.save(ROOT / "Support" / "AppIcon.png")
    big.save(OUT_ICNS, sizes=[(16, 16), (32, 32), (64, 64), (128, 128), (256, 256), (512, 512), (1024, 1024)])
    print("wrote", OUT_ICNS, "and", OUT_MENU)


if __name__ == "__main__":
    main()
