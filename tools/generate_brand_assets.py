#!/usr/bin/env python3
"""Generate the Tally Backup brand mark, Windows icons and preview sheet.

Run from anywhere:
    python3 tools/generate_brand_assets.py

Only Pillow and the Python standard library are required.  Every image is
drawn from scratch with deterministic geometry (no randomness, timestamps or
external image inputs).  Re-running overwrites the generated files.
"""

from __future__ import annotations

import io
import math
import struct
import sys
from functools import lru_cache
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

try:
    from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont
except Exception as exc:  # pragma: no cover - only hit when Pillow is missing
    print("error: Pillow is required (pip install Pillow): %s" % exc, file=sys.stderr)
    raise SystemExit(1)


# ---------------------------------------------------------------------------
# Paths and constants
# ---------------------------------------------------------------------------

ROOT = Path(__file__).resolve().parent.parent
ASSETS_DIR = ROOT / "assets"
TRAY_DIR = ASSETS_DIR / "tray"
BRAND_MARK_PATH = ASSETS_DIR / "brand-mark.png"
APP_ICON_PATH = ASSETS_DIR / "tally-backup.ico"
PREVIEW_PATH = ASSETS_DIR / "brand-preview.png"
README_PATH = ASSETS_DIR / "README.md"

SCRIPT_REL = "tools/generate_brand_assets.py"
ICO_SIZES: Tuple[int, ...] = (16, 20, 24, 32, 40, 48, 64, 128, 256)

# Badge geometry in a 256 x 256 design space.
CANVAS = 256
SUPERSAMPLE = 4
BADGE_MARGIN = 14.0
BADGE_RADIUS = 58.0

# Frames at or below 20 px get a slightly larger glyph and tighter badge margin
# so strokes land on whole pixels instead of blurring into the background.
OPTICAL_SIZE_LIMIT = 20
OPTICAL_BADGE_MARGIN = 13.0
OPTICAL_GLYPH_SCALE = 1.05

RGB = Tuple[int, int, int]

WHITE: RGB = (255, 255, 255)
INK: RGB = (15, 23, 42)
SHADOW_INK: RGB = (5, 12, 30)
MUTED: RGB = (100, 116, 139)
BORDER: RGB = (226, 232, 240)
SOFT_BLUE: RGB = (239, 246, 255)
SKY: RGB = (56, 189, 248)
PREVIEW_BG: RGB = (241, 245, 249)
PREVIEW_PANEL: RGB = (248, 250, 252)
PREVIEW_PANEL_BORDER: RGB = (234, 240, 247)
BODY_TEXT: RGB = (71, 85, 105)

# Resampling aliases (keeps the script friendly to Pillow 9.x and 10+).
try:
    _RESAMPLING = Image.Resampling
    LANCZOS = _RESAMPLING.LANCZOS
    BICUBIC = _RESAMPLING.BICUBIC
    BILINEAR = _RESAMPLING.BILINEAR
    BOX = _RESAMPLING.BOX
except AttributeError:  # pragma: no cover - older Pillow
    LANCZOS = Image.LANCZOS
    BICUBIC = Image.BICUBIC
    BILINEAR = Image.BILINEAR
    BOX = Image.BOX


# ---------------------------------------------------------------------------
# State palette and glyphs
# ---------------------------------------------------------------------------

STATE_SPECS: Tuple[Dict[str, object], ...] = (
    {
        "key": "idle",
        "label": "Idle",
        "caption": "Ready · awaiting backup",
        "base": (37, 99, 235),
        "deep": (29, 78, 216),
        "glyph": "cloud-arrow",
        "glyph_label": "Cloud + upward arrow (brand mark)",
        "meaning": "Waiting for the next backup",
    },
    {
        "key": "running",
        "label": "Running",
        "caption": "Backup in progress",
        "base": (217, 119, 6),
        "deep": (180, 83, 9),
        "glyph": "sync",
        "glyph_label": "Two opposing sync arrows",
        "meaning": "Backup or sync is in progress",
    },
    {
        "key": "ok",
        "label": "OK",
        "caption": "Last backup succeeded",
        "base": (22, 163, 74),
        "deep": (21, 128, 61),
        "glyph": "check",
        "glyph_label": "Check mark",
        "meaning": "Last backup completed successfully",
    },
    {
        "key": "error",
        "label": "Error",
        "caption": "Backup needs attention",
        "base": (220, 38, 38),
        "deep": (185, 28, 28),
        "glyph": "alert",
        "glyph_label": "Exclamation mark",
        "meaning": "Backup failed or needs attention",
    },
    {
        "key": "paused",
        "label": "Paused",
        "caption": "Scheduled backups paused",
        "base": (107, 114, 128),
        "deep": (75, 85, 99),
        "glyph": "pause",
        "glyph_label": "Two pause bars",
        "meaning": "Scheduled backups are paused",
    },
)

STATES: Dict[str, Dict[str, object]] = {s["key"]: s for s in STATE_SPECS}  # type: ignore[misc]
STATE_ORDER: Tuple[str, ...] = tuple(s["key"] for s in STATE_SPECS)  # type: ignore[misc]

# Core brand swatches shown on the contact sheet (hex, needs stronger outline).
CORE_SWATCHES: Tuple[Tuple[str, bool], ...] = (
    ("#2563EB", False),
    ("#1D4ED8", False),
    ("#0F172A", False),
    ("#38BDF8", False),
    ("#EFF6FF", True),
    ("#E2E8F0", True),
    ("#64748B", False),
    ("#FFFFFF", True),
)


def rgb(hex_color: str) -> RGB:
    """Convert '#RRGGBB' to an (r, g, b) tuple."""
    value = hex_color.lstrip("#")
    if len(value) != 6:
        raise ValueError("invalid hex colour: %r" % hex_color)
    return (int(value[0:2], 16), int(value[2:4], 16), int(value[4:6], 16))


def hex_of(color: RGB) -> str:
    return "#%02X%02X%02X" % color


def mix(a: RGB, b: RGB, t: float) -> RGB:
    """Linearly blend two RGB colours; t=0 is a, t=1 is b."""
    t = max(0.0, min(1.0, t))
    return (
        int(round(a[0] + (b[0] - a[0]) * t)),
        int(round(a[1] + (b[1] - a[1]) * t)),
        int(round(a[2] + (b[2] - a[2]) * t)),
    )


def _ramp(width: int, fn, resolution: int = 256) -> Image.Image:
    """Build a square, vertically varying 8-bit mask from a 1-D function."""
    values = []
    for i in range(resolution):
        yn = (i + 0.5) / resolution
        values.append(max(0, min(255, int(round(fn(yn))))))
    strip = Image.new("L", (1, resolution))
    strip.putdata(values)
    return strip.resize((width, width), BILINEAR)


@lru_cache(maxsize=None)
def _badge_gradient(base: RGB, deep: RGB, width: int) -> Image.Image:
    """Diagonal base-to-deep gradient with a soft top-left bloom."""
    n = 96
    grad = Image.new("RGB", (n, n))
    px = grad.load()
    for y in range(n):
        yn = y / (n - 1)
        for x in range(n):
            xn = x / (n - 1)
            t = 0.10 + 0.90 * (0.78 * yn + 0.22 * xn)
            color = mix(base, deep, t)
            dx = (xn - 0.30) * 0.85
            dy = yn - 0.08
            halo = max(0.0, 1.0 - math.hypot(dx, dy) / 0.62) ** 2 * 0.16
            px[x, y] = mix(color, WHITE, halo)
    return grad.resize((width, width), BICUBIC).convert("RGBA")


def _glyph_mask(kind: str, width: int, scale: float, grow: float = 1.0) -> Image.Image:
    """Rasterise a solid white glyph into an L mask at supersampled size.

    ``grow`` scales the glyph about the canvas centre for optical-size frames.
    """
    mask = Image.new("L", (width, width), 0)
    draw = ImageDraw.Draw(mask)

    def px(value: float) -> float:
        return (CANVAS / 2.0 + (value - CANVAS / 2.0) * grow) * scale

    def rounded_rect(x0: float, y0: float, x1: float, y1: float, radius: float, target=None) -> None:
        (target or draw).rounded_rectangle(
            [px(x0), px(y0), px(x1), px(y1)],
            radius=radius * scale * grow,
            fill=255,
        )

    def circle(cx: float, cy: float, radius: float, target=None) -> None:
        (target or draw).ellipse(
            [px(cx - radius), px(cy - radius), px(cx + radius), px(cy + radius)],
            fill=255,
        )

    def polygon(points: Sequence[Tuple[float, float]], target=None) -> None:
        (target or draw).polygon([(px(x), px(y)) for x, y in points], fill=255)

    def stroke(points: Sequence[Tuple[float, float]], thickness: float, target=None) -> None:
        target_draw = target or draw
        coords = [(px(x), px(y)) for x, y in points]
        line_width = max(1, int(round(thickness * scale * grow)))
        target_draw.line(coords, fill=255, width=line_width, joint="curve")
        radius = line_width / 2.0
        for x, y in (coords[0], coords[-1]):
            target_draw.ellipse([x - radius, y - radius, x + radius, y + radius], fill=255)

    if kind == "cloud-arrow":
        # Brand mark: a bold upward arrow cut out of a solid cloud.
        rounded_rect(44, 130, 212, 196, 33)
        circle(90, 136, 36)
        circle(140, 102, 44)
        circle(178, 138, 32)
        cut = Image.new("L", (width, width), 0)
        cut_draw = ImageDraw.Draw(cut)
        polygon([(128, 96), (94, 140), (162, 140)], cut_draw)
        rounded_rect(114, 132, 142, 172, 14, cut_draw)
        mask = ImageChops.subtract(mask, cut)
    elif kind == "sync":
        # Filled two-way arrows: larger and cleaner than stroked arrows at 16 px.
        rounded_rect(62, 82, 162, 108, 13)
        polygon([(156, 64), (204, 95), (156, 126)])
        rounded_rect(94, 148, 194, 174, 13)
        polygon([(100, 131), (52, 162), (100, 193)])
    elif kind == "check":
        stroke([(72, 132), (112, 172), (184, 86)], 32)
    elif kind == "alert":
        # Capsule-style exclamation mark.
        rounded_rect(111, 52, 145, 148, 17)
        circle(128, 184, 17)
    elif kind == "pause":
        rounded_rect(74, 60, 112, 196, 17)
        rounded_rect(144, 60, 182, 196, 17)
    else:  # pragma: no cover - defensive guard
        raise ValueError("unknown glyph kind: %r" % (kind,))
    return mask


@lru_cache(maxsize=None)
def _badge_mask(width: int, scale: float, margin: float) -> Image.Image:
    mask = Image.new("L", (width, width), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [
            margin * scale,
            margin * scale,
            (CANVAS - margin) * scale - 1.0,
            (CANVAS - margin) * scale - 1.0,
        ],
        radius=BADGE_RADIUS * scale,
        fill=255,
    )
    return mask


@lru_cache(maxsize=None)
def _badge_coverage(size: int, margin: float) -> Image.Image:
    """Exact rounded-square coverage at output size, without filter ringing.

    The supersampled canvas uses LANCZOS for crisp interior edges, whose kernel
    can leave a faint alpha ring just outside the silhouette.  Multiplying by a
    box-filtered analytical coverage mask removes that ring and guarantees the
    transparent padding is truly transparent in every frame.
    """
    ss = 8
    width = size * ss
    scale = width / float(CANVAS)
    mask = Image.new("L", (width, width), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [
            margin * scale,
            margin * scale,
            (CANVAS - margin) * scale - 1.0,
            (CANVAS - margin) * scale - 1.0,
        ],
        radius=BADGE_RADIUS * scale,
        fill=255,
    )
    return mask.resize((size, size), BOX)


def _unpremultiply(image: Image.Image) -> Image.Image:
    """Undo the premultiplied-RGB result of downsampling RGBA over black.

    Pillow resizes RGBA channels independently.  Because everything outside the
    badge is (0, 0, 0, 0), the RGB channels produced by LANCZOS are already
    multiplied by coverage.  Dividing by coverage restores true edge colours so
    the icons have no dark fringe on light taskbars.
    """
    out = image.convert("RGBA")
    px = out.load()
    w, h = out.size
    for y in range(h):
        for x in range(w):
            r, g, b, a = px[x, y]
            if a == 0:
                px[x, y] = (0, 0, 0, 0)
            elif a < 255:
                px[x, y] = (
                    min(255, (r * 255 + a // 2) // a),
                    min(255, (g * 255 + a // 2) // a),
                    min(255, (b * 255 + a // 2) // a),
                    a,
                )
    return out


def render_badge(state: str, size: int, supersample: int = SUPERSAMPLE) -> Image.Image:
    """Render one rounded-square state badge at an exact pixel size.

    The artwork is drawn in a 256-unit design space, supersampled, then
    downsampled with LANCZOS for every frame independently.
    """
    if state not in STATES:
        raise ValueError("unknown state: %r" % (state,))
    if size < 1:
        raise ValueError("size must be positive")
    spec = STATES[state]
    base = spec["base"]  # type: ignore[assignment]
    deep = spec["deep"]  # type: ignore[assignment]

    width = size * supersample
    scale = width / float(CANVAS)
    optical = size <= OPTICAL_SIZE_LIMIT
    margin = OPTICAL_BADGE_MARGIN if optical else BADGE_MARGIN
    grow = OPTICAL_GLYPH_SCALE if optical else 1.0

    # 1. Rounded-square gradient badge.
    gradient = _badge_gradient(base, deep, width)  # type: ignore[arg-type]
    mask = _badge_mask(width, scale, margin)
    tile = Image.composite(gradient, Image.new("RGBA", (width, width), (0, 0, 0, 0)), mask)

    # 2. Subtle darker bottom for depth.
    def bottom_shade(yn: float) -> float:
        return (max(0.0, (yn - 0.62) / 0.38) ** 1.6) * 24.0

    shade_mask = ImageChops.multiply(_ramp(width, bottom_shade), mask)
    tile = Image.composite(
        Image.new("RGBA", (width, width), SHADOW_INK + (255,)), tile, shade_mask
    )

    # 3. Flat, solid white glyph.
    glyph = _glyph_mask(str(spec["glyph"]), width, scale, grow)
    tile = Image.composite(
        Image.new("RGBA", (width, width), WHITE + (255,)),
        tile,
        ImageChops.multiply(glyph, mask),
    )

    # 4. Clean transparent silhouette, downsample and restore edge colour.
    alpha = ImageChops.multiply(tile.getchannel("A"), mask)
    tile.putalpha(alpha)
    downsampled = tile.resize((size, size), LANCZOS)
    out = _unpremultiply(downsampled)

    # 5. Remove LANCZOS alpha ringing outside the badge silhouette.
    coverage = _badge_coverage(size, margin)
    out_alpha = ImageChops.multiply(out.getchannel("A"), coverage)
    out.putalpha(out_alpha)
    # Zero out RGB wherever the final alpha is fully transparent.
    clear_mask = out_alpha.point(lambda v: 255 if v == 0 else 0)
    out = Image.composite(Image.new("RGBA", (size, size), (0, 0, 0, 0)), out, clear_mask)
    return out


# ---------------------------------------------------------------------------
# ICO container writer (32-bit DIB frames + PNG-compressed 256 frame)
# ---------------------------------------------------------------------------


def _dib_frame(image: Image.Image) -> bytes:
    """Return a 32-bit bottom-up BMP/DIB frame with an AND transparency mask."""
    rgba = image.convert("RGBA")
    w, h = rgba.size
    px = rgba.load()

    header = struct.pack(
        "<IiiHHIIiiII",
        40,          # biSize
        w,           # biWidth
        h * 2,       # biHeight: XOR bitmap + AND mask
        1,           # biPlanes
        32,          # biBitCount
        0,           # biCompression: BI_RGB
        w * h * 4,   # biSizeImage
        0, 0, 0, 0,  # pixels per metre, palette counts
    )

    xor = bytearray()
    for y in range(h - 1, -1, -1):
        for x in range(w):
            r, g, b, a = px[x, y]
            xor.extend((b, g, r, a))

    stride = ((w + 31) // 32) * 4
    and_mask = bytearray()
    for y in range(h - 1, -1, -1):
        row = bytearray(stride)
        for x in range(w):
            if px[x, y][3] < 128:
                row[x // 8] |= 0x80 >> (x % 8)
        and_mask.extend(row)

    return header + bytes(xor) + bytes(and_mask)


def _png_frame(image: Image.Image) -> bytes:
    buffer = io.BytesIO()
    image.save(buffer, format="PNG", optimize=True)
    return buffer.getvalue()


def write_ico(path: Path, images: Sequence[Image.Image], sizes: Sequence[int]) -> None:
    """Write a real multi-resolution Windows ICO file.

    Frames below 256 px are stored as 32-bit DIBs with AND masks for maximum
    compatibility (Explorer, shortcuts, installer tooling).  The 256 px frame is
    PNG-compressed, as is standard for modern Windows icon files.
    """
    frames: List[Tuple[int, bytes]] = []
    for size, image in zip(sizes, images):
        if image.size != (size, size):
            raise ValueError("ICO frame size mismatch: expected %d, got %r" % (size, image.size))
        data = _png_frame(image) if size >= 256 else _dib_frame(image)
        frames.append((size, data))

    header = struct.pack("<HHH", 0, 1, len(frames))
    offset = 6 + 16 * len(frames)
    entries = bytearray()
    payload = bytearray()
    for size, data in frames:
        dimension = 0 if size >= 256 else size
        entries.extend(
            struct.pack(
                "<BBBBHHII",
                dimension,
                dimension,
                0,              # colour count (0 = true colour)
                0,              # reserved
                1,              # planes
                32,             # bits per pixel
                len(data),
                offset,
            )
        )
        payload.extend(data)
        padding = (-len(data)) % 4
        payload.extend(b"\x00" * padding)
        offset += len(data) + padding

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(header + bytes(entries) + bytes(payload))


# ---------------------------------------------------------------------------
# Preview sheet typography and helpers
# ---------------------------------------------------------------------------

# Bundled variable font used for all preview typography when available.
BUNDLED_FONT_PATH = ASSETS_DIR / "fonts" / "NexaTextPro-VF.ttf"
_FONT_WEIGHTS: Dict[str, int] = {
    "bold": 700,
    "semibold": 600,
    "medium": 500,
    "regular": 400,
}

_FONT_CANDIDATES: Dict[str, Sequence[Tuple[str, int]]] = {
    "bold": (
        ("/System/Library/Fonts/Avenir Next.ttc", 0),
        ("/System/Library/Fonts/Supplemental/Arial Bold.ttf", 0),
        ("C:/Windows/Fonts/segoeuib.ttf", 0),
        ("C:/Windows/Fonts/arialbd.ttf", 0),
        ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 0),
    ),
    "semibold": (
        ("/System/Library/Fonts/Avenir Next.ttc", 2),
        ("/System/Library/Fonts/Supplemental/Arial Bold.ttf", 0),
        ("C:/Windows/Fonts/seguisb.ttf", 0),
        ("C:/Windows/Fonts/arialbd.ttf", 0),
        ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 0),
    ),
    "medium": (
        ("/System/Library/Fonts/Avenir Next.ttc", 5),
        ("/System/Library/Fonts/Supplemental/Arial.ttf", 0),
        ("C:/Windows/Fonts/segoeui.ttf", 0),
        ("C:/Windows/Fonts/arial.ttf", 0),
        ("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0),
    ),
    "regular": (
        ("/System/Library/Fonts/Avenir Next.ttc", 7),
        ("/System/Library/Fonts/Supplemental/Arial.ttf", 0),
        ("C:/Windows/Fonts/segoeui.ttf", 0),
        ("C:/Windows/Fonts/arial.ttf", 0),
        ("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0),
    ),
}


def _load_font(path: str, index: int, size: int, weight: Optional[int] = None):
    fnt = ImageFont.truetype(path, size, index=index)
    if weight is not None:
        fnt.set_variation_by_axes([weight])
    return fnt


@lru_cache(maxsize=None)
def _resolve_font(role: str) -> Optional[Tuple[str, int, Optional[int]]]:
    candidates: List[Tuple[str, int, Optional[int]]] = []
    weight = _FONT_WEIGHTS.get(role)
    if weight is not None and BUNDLED_FONT_PATH.is_file():
        candidates.append((str(BUNDLED_FONT_PATH), 0, weight))
    candidates.extend(
        (path, index, None)
        for path, index in _FONT_CANDIDATES.get(role, _FONT_CANDIDATES["regular"])
    )
    for path, index, candidate_weight in candidates:
        try:
            _load_font(path, index, 24, candidate_weight)
            return (path, index, candidate_weight)
        except (AttributeError, OSError, ValueError):
            continue
    return None


@lru_cache(maxsize=None)
def font(role: str, size: int):
    resolved = _resolve_font(role)
    if resolved is not None:
        try:
            return _load_font(resolved[0], resolved[1], size, resolved[2])
        except (AttributeError, OSError, ValueError):
            pass
    try:  # Pillow 10.1+ ships a scalable fallback font.
        return ImageFont.load_default(size=size)
    except TypeError:  # pragma: no cover - very old Pillow
        return ImageFont.load_default()


def tracked_width(text: str, fnt, tracking: float) -> float:
    if not text:
        return 0.0
    return sum(fnt.getlength(ch) for ch in text) + tracking * (len(text) - 1)


def draw_tracked(
    draw: ImageDraw.ImageDraw,
    x: float,
    y: float,
    text: str,
    fnt,
    fill,
    tracking: float = 1.6,
    align: str = "left",
) -> float:
    """Draw letter-spaced text (top-anchored) and return its width."""
    width = tracked_width(text, fnt, tracking)
    if align == "right":
        x -= width
    elif align == "center":
        x -= width / 2.0
    for ch in text:
        draw.text((x, y), ch, font=fnt, fill=fill)
        x += fnt.getlength(ch) + tracking
    return width


def panel(
    canvas: Image.Image,
    box: Tuple[float, float, float, float],
    radius: float,
    fill,
    outline=None,
    outline_width: int = 1,
    shadow: Optional[Tuple[int, int, int, int]] = None,
) -> None:
    """Draw a rounded panel with an optional soft shadow (dx, dy, blur, alpha)."""
    if shadow is not None:
        dx, dy, blur, alpha = shadow
        # Render the blurred shadow only inside its padded bounding box instead
        # of allocating a full-canvas layer.  Padding matches paste_with_shadow
        # so the Gaussian blur sees the same transparent surroundings.
        pad = int(math.ceil(blur * 3.0)) + 2
        left = max(0, int(math.floor(min(box[0], box[0] + dx))) - pad)
        top = max(0, int(math.floor(min(box[1], box[1] + dy))) - pad)
        right = min(canvas.width, int(math.ceil(max(box[2], box[2] + dx))) + pad)
        bottom = min(canvas.height, int(math.ceil(max(box[3], box[3] + dy))) + pad)
        if right > left and bottom > top:
            layer = Image.new("RGBA", (right - left, bottom - top), (0, 0, 0, 0))
            ImageDraw.Draw(layer).rounded_rectangle(
                (box[0] + dx - left, box[1] + dy - top, box[2] + dx - left, box[3] + dy - top),
                radius=radius,
                fill=SHADOW_INK + (alpha,),
            )
            layer = layer.filter(ImageFilter.GaussianBlur(blur))
            canvas.alpha_composite(layer, (left, top))
    draw = ImageDraw.Draw(canvas)
    draw.rounded_rectangle(
        box,
        radius=radius,
        fill=fill,
        outline=outline,
        width=outline_width if outline is not None else 0,
    )


def _tracked_pill(
    draw: ImageDraw.ImageDraw,
    x: float,
    y: float,
    height: int,
    text: str,
    fnt,
    fill,
    text_fill,
    tracking: float = 1.5,
    pad_x: int = 12,
    outline=None,
) -> Tuple[float, float, float, float]:
    """Draw a rounded pill with vertically centred tracked uppercase text."""
    width = tracked_width(text, fnt, tracking) + pad_x * 2
    draw.rounded_rectangle(
        (x, y, x + width, y + height),
        radius=height / 2.0,
        fill=fill,
        outline=outline,
        width=1 if outline is not None else 0,
    )
    bbox = fnt.getbbox(text)
    ty = y + height / 2.0 - (bbox[1] + bbox[3]) / 2.0
    draw_tracked(draw, x + pad_x, ty, text, fnt, text_fill, tracking)
    return (x, y, x + width, y + height)


def paste_with_shadow(
    canvas: Image.Image,
    icon: Image.Image,
    x: int,
    y: int,
    blur: float,
    offset_y: int,
    opacity: float,
) -> None:
    """Alpha-composite an RGBA icon with a soft, blurred drop shadow."""
    pad = int(math.ceil(blur * 3.0)) + 2
    mask = Image.new("L", (icon.width + 2 * pad, icon.height + 2 * pad), 0)
    mask.paste(icon.getchannel("A"), (pad, pad))
    mask = mask.filter(ImageFilter.GaussianBlur(blur))
    mask = mask.point(lambda v: int(round(v * opacity)))
    shadow = Image.new("RGBA", mask.size, SHADOW_INK + (255,))
    shadow.putalpha(mask)
    canvas.alpha_composite(shadow, (x - pad, y - pad + offset_y))
    canvas.alpha_composite(icon, (x, y))


def circular_crop(icon: Image.Image) -> Image.Image:
    """Crop an icon to a clean anti-aliased circle for the round preview."""
    size = icon.width
    ss = 4
    mask = Image.new("L", (size * ss, size * ss), 0)
    ImageDraw.Draw(mask).ellipse([0, 0, size * ss - 1, size * ss - 1], fill=255)
    mask = mask.resize((size, size), LANCZOS)
    out = icon.copy()
    out.putalpha(ImageChops.multiply(icon.getchannel("A"), mask))
    return out


@lru_cache(maxsize=None)
def _preview_icon(state: str, size: int) -> Image.Image:
    return render_badge(state, size)


# ---------------------------------------------------------------------------
# Contact sheet
# ---------------------------------------------------------------------------

PREVIEW_W, PREVIEW_H = 1600, 1320
CARD_TOP, CARD_W, CARD_H, CARD_GAP = 732, 280, 500, 18


def build_preview() -> Image.Image:
    """Compose the brand + tray state contact sheet."""
    canvas = Image.new("RGBA", (PREVIEW_W, PREVIEW_H), PREVIEW_BG + (255,))

    # ---- Header ----------------------------------------------------------
    paste_with_shadow(canvas, _preview_icon("idle", 64), 64, 46, blur=6, offset_y=3, opacity=0.16)
    draw = ImageDraw.Draw(canvas)
    draw.text((146, 82), "Tally Backup", font=font("bold", 42), fill=INK, anchor="ls")
    draw.text(
        (147, 111),
        "Brand mark & tray state system",
        font=font("medium", 20),
        fill=MUTED,
        anchor="ls",
    )
    draw_tracked(
        draw,
        1536,
        55,
        "VISUAL IDENTITY SHEET",
        font("bold", 13),
        (37, 99, 235),
        tracking=2.4,
        align="right",
    )
    draw.text(
        (1536, 96),
        "Brand mark · app icon · five tray states",
        font=font("regular", 16),
        fill=MUTED,
        anchor="rs",
    )

    # ---- Hero card -------------------------------------------------------
    panel(canvas, (64, 166, 1536, 598), 28, WHITE, BORDER, 2, shadow=(0, 10, 24, 24))
    panel(canvas, (96, 198, 468, 566), 24, SOFT_BLUE, (219, 234, 254), 2)
    draw = ImageDraw.Draw(canvas)

    _tracked_pill(
        draw,
        116,
        216,
        24,
        "PRIMARY MARK",
        font("bold", 11),
        WHITE,
        (29, 78, 216),
        tracking=1.6,
        pad_x=12,
        outline=(219, 234, 254),
    )
    paste_with_shadow(
        canvas, _preview_icon("idle", 272), 146, 250, blur=8, offset_y=8, opacity=0.20
    )
    draw = ImageDraw.Draw(canvas)
    draw.text(
        (282, 546),
        "256 px master · transparent PNG",
        font=font("medium", 13),
        fill=(37, 99, 235),
        anchor="ms",
    )

    draw_tracked(draw, 500, 202, "THE BRAND MARK", font("bold", 13), (37, 99, 235), tracking=2.2)
    draw.text((499, 222), "Cloud-backed backup.", font=font("semibold", 48), fill=INK)
    body_font = font("regular", 19)
    draw.text(
        (501, 298),
        "A bold upward arrow lifts through a solid cloud — one clear mark",
        font=body_font,
        fill=BODY_TEXT,
    )
    draw.text(
        (501, 327),
        "for Tally data that is verified, organized, and safely off-site.",
        font=body_font,
        fill=BODY_TEXT,
    )

    # Lower strip: optical size test + core palette.
    panel(canvas, (500, 388, 1504, 558), 18, PREVIEW_PANEL, BORDER, 1)
    draw = ImageDraw.Draw(canvas)
    label_font = font("bold", 11)
    draw_tracked(draw, 524, 405, "OPTICAL SIZE TEST", label_font, MUTED, tracking=1.7)
    draw_tracked(draw, 918, 405, "CORE PALETTE", label_font, MUTED, tracking=1.7)
    draw.line([(892, 406), (892, 540)], fill=BORDER, width=2)

    optical = ((64, 20), (48, 20), (40, 18), (32, 18), (24, 18), (16, 16))
    x = 524
    for size, gap in optical:
        canvas.alpha_composite(_preview_icon("idle", size), (x, 490 - size // 2))
        draw = ImageDraw.Draw(canvas)
        draw.text(
            (x + size / 2.0, 528),
            str(size),
            font=font("medium", 11),
            fill=MUTED,
            anchor="ma",
        )
        x += size + gap

    swatch_x = 918
    for color_hex, strong_outline in CORE_SWATCHES:
        outline = (203, 213, 225) if strong_outline else mix(INK, WHITE, 0.88)
        draw.rounded_rectangle(
            (swatch_x, 436, swatch_x + 63, 484),
            radius=10,
            fill=rgb(color_hex),
            outline=outline,
            width=1,
        )
        draw.text(
            (swatch_x + 1, 492),
            color_hex,
            font=font("medium", 11),
            fill=BODY_TEXT,
        )
        swatch_x += 71

    # ---- Section heading -------------------------------------------------
    draw.text((64, 680), "Tray state system", font=font("semibold", 32), fill=INK, anchor="ls")
    draw.text(
        (1536, 678),
        "One silhouette, five clear signals — verified at 16 px on light and dark.",
        font=font("regular", 17),
        fill=MUTED,
        anchor="rs",
    )

    # ---- Five state cards ------------------------------------------------
    for index, key in enumerate(STATE_ORDER):
        spec = STATES[key]
        base = spec["base"]  # type: ignore[assignment]
        deep = spec["deep"]  # type: ignore[assignment]
        sx = 64 + index * (CARD_W + CARD_GAP)
        sy = CARD_TOP

        panel(
            canvas,
            (sx, sy, sx + CARD_W, sy + CARD_H),
            24,
            WHITE,
            BORDER,
            1,
            shadow=(0, 8, 20, 22),
        )
        draw = ImageDraw.Draw(canvas)

        # Header: name, description, hex pill.
        draw.text((sx + 22, sy + 22), str(spec["label"]), font=font("semibold", 24), fill=INK)
        draw.text(
            (sx + 22, sy + 55),
            str(spec["caption"]),
            font=font("regular", 14),
            fill=MUTED,
        )
        pill_text = hex_of(base)  # type: ignore[arg-type]
        pill_font = font("medium", 12)
        pill_w = int(round(pill_font.getlength(pill_text))) + 20
        pill_x1 = sx + CARD_W - 18
        pill_x0 = pill_x1 - pill_w
        draw.rounded_rectangle(
            (pill_x0, sy + 24, pill_x1, sy + 48),
            radius=12,
            fill=mix(base, WHITE, 0.88),  # type: ignore[arg-type]
        )
        draw.text(
            (pill_x0 + pill_w / 2.0, sy + 36),
            pill_text,
            font=pill_font,
            fill=deep,
            anchor="mm",
        )

        # Preview panel: large 128 px mark + 72 px circular crop.
        px0, py0 = sx + 16, sy + 80
        panel(canvas, (px0, py0, px0 + 248, py0 + 190), 18, PREVIEW_PANEL, PREVIEW_PANEL_BORDER, 1)
        large = _preview_icon(key, 128)
        paste_with_shadow(canvas, large, px0 + 18, py0 + 22, blur=6, offset_y=5, opacity=0.20)
        circle = circular_crop(_preview_icon(key, 72))
        paste_with_shadow(canvas, circle, px0 + 160, py0 + 50, blur=5, offset_y=4, opacity=0.18)
        draw = ImageDraw.Draw(canvas)
        caption_font = font("bold", 11)
        draw_tracked(
            draw,
            px0 + 18 + 64,
            py0 + 160,
            "LARGE",
            caption_font,
            MUTED,
            tracking=1.5,
            align="center",
        )
        draw_tracked(
            draw,
            px0 + 160 + 36,
            py0 + 160,
            "CIRCLE",
            caption_font,
            MUTED,
            tracking=1.5,
            align="center",
        )

        # Tray size ladder on light: 64 / 32 / 24 / 16 px.
        draw_tracked(
            draw, sx + 22, sy + 284, "TRAY SIZES · LIGHT", font("bold", 11), MUTED, tracking=1.4
        )
        for size, dx in ((64, 22), (32, 119), (24, 184), (16, 242)):
            canvas.alpha_composite(_preview_icon(key, size), (sx + dx, sy + 338 - size // 2))
            draw = ImageDraw.Draw(canvas)
            draw.text(
                (sx + dx + size / 2.0, sy + 382),
                str(size),
                font=font("medium", 11),
                fill=MUTED,
                anchor="ma",
            )

        # Dark tray strip: 32 / 24 / 16 px on #0F172A.
        dx0, dy0, dx1, dy1 = sx + 16, sy + 414, sx + 264, sy + 470
        panel(canvas, (dx0, dy0, dx1, dy1), 14, INK)
        draw = ImageDraw.Draw(canvas)
        draw_tracked(draw, dx0 + 14, dy0 + 12, "ON DARK", font("bold", 10), (148, 163, 184), tracking=1.2)
        draw.text(
            (dx0 + 14, dy0 + 27),
            "16 · 24 · 32",
            font=font("regular", 10),
            fill=(125, 140, 160),
        )
        for size, dx in ((32, 148), (24, 194), (16, 232)):
            canvas.alpha_composite(_preview_icon(key, size), (sx + dx, sy + 442 - size // 2))
        draw = ImageDraw.Draw(canvas)

    # ---- Footer ----------------------------------------------------------
    draw.text(
        (64, 1280),
        "Tally Backup · Brand & tray icon sheet",
        font=font("medium", 14),
        fill=MUTED,
        anchor="ls",
    )
    draw.text(
        (1536, 1280),
        "Regenerate: python3 " + SCRIPT_REL,
        font=font("regular", 13),
        fill=MUTED,
        anchor="rs",
    )
    return canvas.convert("RGB")


# ---------------------------------------------------------------------------
# README
# ---------------------------------------------------------------------------


def build_readme() -> str:
    state_rows = []
    for spec in STATE_SPECS:
        state_rows.append(
            "| `{key}` | `{base}` | `{deep}` | {glyph} | {meaning} |".format(
                key=spec["key"],
                base=hex_of(spec["base"]),  # type: ignore[arg-type]
                deep=hex_of(spec["deep"]),  # type: ignore[arg-type]
                glyph=spec["glyph_label"],
                meaning=spec["meaning"],
            )
        )
    state_table = "\n".join(state_rows)
    return """# Tally Backup — brand & tray icon assets

Brand identity and Windows tray-state icon set for **Tally Backup**, the small
tray app that backs up Tally accounting backup folders to Google Cloud Storage.

## Files

| File | What it is |
| --- | --- |
| `assets/brand-mark.png` | 256 × 256 transparent PNG master brand mark (no wordmark). Use for headers, about panels and documentation. |
| `assets/tally-backup.ico` | Multi-resolution Windows app / shortcut / `.exe` icon using the branded idle blue mark. Frames: 16, 20, 24, 32, 40, 48, 64, 128 and 256 px. |
| `assets/tray/tray-idle.ico` | Tray state: **Idle** — `#2563EB` blue badge with the cloud + upward-arrow brand glyph. |
| `assets/tray/tray-running.ico` | Tray state: **Running** — `#D97706` amber badge with bold two-way sync arrows. |
| `assets/tray/tray-ok.ico` | Tray state: **OK** — `#16A34A` green badge with a white check mark. |
| `assets/tray/tray-error.ico` | Tray state: **Error** — `#DC2626` red badge with a white exclamation mark. |
| `assets/tray/tray-paused.ico` | Tray state: **Paused** — `#6B7280` gray badge with white pause bars. |
| `assets/brand-preview.png` | 1600 × 1320 contact sheet for visual review: master mark, core palette, optical size tests, and all five tray states at 16 / 24 / 32 / 64 px, as large and circular previews, and on a dark tray strip. Documentation only. |
| `tools/generate_brand_assets.py` | Deterministic generator for every file listed above (including this README). Pillow only; numpy is not required. |

Every ICO contains the same nine frames: **16, 20, 24, 32, 40, 48, 64, 128 and
256 px**. Frames up to 128 px are stored as 32-bit DIBs with AND transparency
masks; the 256 px frame is PNG-compressed.

## State palette

| State | Base | Deep shade | White glyph | Meaning |
| --- | --- | --- | --- | --- |
{state_table}

Core brand palette: primary `#2563EB`, deep `#1D4ED8`, dark ink `#0F172A`, sky
accent `#38BDF8`, white `#FFFFFF`, soft blue `#EFF6FF`, border `#E2E8F0`,
muted `#64748B`. The "deep" column above is the lower end of each badge's
subtle vertical gradient; the base colour remains the state's dominant signal.

## Design notes

- **One shape language.** Every icon is the same rounded-square badge (256-unit
  design grid, 14-unit transparent margin, 58-unit corner radius) with a bold
  solid white glyph, so the five states read as a family in the notification
  area.
- **Built for 16 px.** Glyphs are filled silhouettes rather than thin strokes,
  and sit inside a clean safe area. Frames at 20 px and below get a tighter
  13-unit margin and a 5 % larger glyph to keep edges crisp. The 16 px frames
  were checked on both light and dark backgrounds in
  `assets/brand-preview.png`.
- **Clean depth.** Each badge gets a base-to-deep diagonal gradient, a soft
  top-left bloom and a subtle darker bottom edge. Glyphs are flat white with no
  drop shadow and badges have no rim or outer shadow, so they stay crisp on any
  taskbar colour.
- **No tiny details.** The brand mark is a bold upward arrow cut out of a solid
  cloud: backup (the arrow) to the cloud (Tally's off-site destination). The
  running state swaps the mark for filled two-way sync arrows, and OK, Error
  and Paused use the familiar check, exclamation and pause symbols — each
  distinguishable from the others even at 16 px.
- **Rendering.** Each frame is drawn independently at 4× supersampling in its
  target size and downsampled with LANCZOS. RGBA edge pixels are
  un-premultiplied after resizing to avoid dark fringes on light backgrounds.

## Regenerate

From the repository root:

```bash
python3 tools/generate_brand_assets.py
```

Requires Python 3.9+ and Pillow (built and tested with Pillow 11.3). The script:

1. creates `assets/` and `assets/tray/` if needed,
2. regenerates the brand mark, all six ICOs, the contact sheet and this README,
3. verifies file existence, dimensions, ICO directory entries, frame sizes and
   that every ICO opens with Pillow,
4. prints a concise summary and exits non-zero on any error.

The output is deterministic: there is no randomness, timestamp or network
access, and re-running produces the same binary assets. Preview typography uses
the bundled Nexa Text Pro variable font (`assets/fonts/NexaTextPro-VF.ttf`) at
weights 700 (bold), 600 (semibold), 500 (medium) and 400 (regular). Only if that
font is missing or cannot be loaded does it fall back to the first available
system font from a platform list (Avenir Next on macOS, Segoe UI on Windows,
DejaVu Sans on Linux), which can vary the documentation sheet's text
rasterisation slightly by machine while the icons do not change.

The `.ps1` application scripts are intentionally untouched by this generator;
they can reference the generated icon paths directly.
""".format(state_table=state_table)


# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------


def _parse_ico_directory(data: bytes) -> List[Tuple[int, int, int, int]]:
    """Return (width, height, bytes_in_resource, offset) for each ICO entry."""
    if len(data) < 6:
        raise ValueError("file is too short to be an ICO")
    reserved, kind, count = struct.unpack_from("<HHH", data, 0)
    if reserved != 0 or kind != 1:
        raise ValueError("not a valid ICO header")
    if len(data) < 6 + 16 * count:
        raise ValueError("truncated ICO directory")
    entries = []
    for index in range(count):
        w, h, _colors, _reserved, _planes, _bpp, nbytes, offset = struct.unpack_from(
            "<BBBBHHII", data, 6 + 16 * index
        )
        entries.append((256 if w == 0 else w, 256 if h == 0 else h, nbytes, offset))
    return entries


def verify_outputs() -> List[str]:
    """Validate every generated file; raise ValueError on any mismatch."""
    messages: List[str] = []

    # 1. Brand mark PNG.
    if not BRAND_MARK_PATH.is_file():
        raise ValueError("missing %s" % BRAND_MARK_PATH.relative_to(ROOT))
    with Image.open(BRAND_MARK_PATH) as im:
        if im.format != "PNG" or im.size != (256, 256) or im.mode != "RGBA":
            raise ValueError("brand-mark.png has wrong format/size/mode: %r %r %r" % (im.format, im.size, im.mode))
        alpha = im.getchannel("A")
        if alpha.getpixel((0, 0)) != 0 or alpha.getpixel((255, 255)) != 0:
            raise ValueError("brand-mark.png corners must be transparent")
        if alpha.getpixel((128, 128)) != 255:
            raise ValueError("brand-mark.png centre must be opaque")
        bbox = alpha.getbbox()
        if bbox is None or bbox[0] < 12 or bbox[1] < 12 or bbox[2] > 244 or bbox[3] > 244:
            raise ValueError("brand-mark.png badge padding is incorrect: %r" % (bbox,))
    messages.append("brand-mark.png: 256x256 RGBA, transparent corners, alpha bounds %r" % (bbox,))

    # 2. ICO files.
    expected = {"tally-backup.ico": APP_ICON_PATH, "tray-idle.ico": TRAY_DIR / "tray-idle.ico"}
    for key in STATE_ORDER[1:]:
        expected["tray-%s.ico" % key] = TRAY_DIR / ("tray-%s.ico" % key)

    for name, path in expected.items():
        if not path.is_file():
            raise ValueError("missing %s" % path.relative_to(ROOT))
        data = path.read_bytes()
        entries = _parse_ico_directory(data)
        if len(entries) != len(ICO_SIZES):
            raise ValueError("%s: expected %d ICO entries, found %d" % (name, len(ICO_SIZES), len(entries)))
        got_sizes = []
        for index, (w, h, nbytes, offset) in enumerate(entries):
            if w != h:
                raise ValueError("%s: non-square ICO frame %dx%d" % (name, w, h))
            if offset + nbytes > len(data):
                raise ValueError("%s: frame data extends past end of file" % name)
            payload = data[offset : offset + nbytes]
            if w >= 256:
                if payload[:8] != b"\x89PNG\r\n\x1a\n":
                    raise ValueError("%s: 256 px frame must be PNG-compressed" % name)
            else:
                if struct.unpack_from("<I", payload, 0)[0] != 40:
                    raise ValueError("%s: %d px frame is not a BITMAPINFOHEADER DIB" % (name, w))
            got_sizes.append(w)
        if tuple(got_sizes) != ICO_SIZES:
            raise ValueError("%s: wrong frame sizes %r" % (name, got_sizes))

        with Image.open(path) as ico:
            if ico.format != "ICO":
                raise ValueError("%s did not open as ICO" % name)
            p_sizes = sorted({w for w, _h in ico.ico.sizes()})
            if tuple(p_sizes) != ICO_SIZES:
                raise ValueError("%s: Pillow reports wrong sizes %r" % (name, p_sizes))
            for size in ICO_SIZES:
                frame = ico.ico.getimage((size, size))
                if frame.size != (size, size) or frame.mode != "RGBA":
                    raise ValueError("%s: frame %d failed to decode" % (name, size))
                if frame.getpixel((0, 0))[3] != 0:
                    raise ValueError("%s: frame %d corner is not transparent" % (name, size))
        messages.append("%s: 9 frames [16, 20, 24, 32, 40, 48, 64, 128, 256], %d bytes" % (name, len(data)))

    # 3. Preview PNG: exact pixel match against a fresh render.
    if not PREVIEW_PATH.is_file():
        raise ValueError("missing assets/brand-preview.png")
    expected_preview = build_preview()
    with Image.open(PREVIEW_PATH) as preview:
        if preview.format != "PNG" or preview.size != (PREVIEW_W, PREVIEW_H):
            raise ValueError("brand-preview.png has wrong format/size: %r %r" % (preview.format, preview.size))
        if preview.mode != "RGB":
            raise ValueError("brand-preview.png should be RGB, got %s" % preview.mode)
        if preview.tobytes() != expected_preview.tobytes():
            raise ValueError("brand-preview.png pixels do not match a fresh render")
    messages.append(
        "brand-preview.png: %dx%d RGB, pixel-exact match with fresh render" % (PREVIEW_W, PREVIEW_H)
    )

    # 4. README: exact UTF-8 text match against the generated content.
    if not README_PATH.is_file():
        raise ValueError("missing assets/README.md")
    expected_readme = build_readme()
    actual_readme = README_PATH.read_text(encoding="utf-8")
    if actual_readme != expected_readme:
        raise ValueError(
            "assets/README.md does not match generated content (%d vs %d characters)"
            % (len(actual_readme), len(expected_readme))
        )
    messages.append("README.md: %d bytes, exact text match with generator" % README_PATH.stat().st_size)
    return messages


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------


def generate() -> None:
    ASSETS_DIR.mkdir(parents=True, exist_ok=True)
    TRAY_DIR.mkdir(parents=True, exist_ok=True)

    # Master brand mark (also the idle state and the app icon source).
    brand_mark = render_badge("idle", 256)
    brand_mark.save(BRAND_MARK_PATH, format="PNG", optimize=True)

    frame_cache: Dict[str, Dict[int, Image.Image]] = {}
    for key in STATE_ORDER:
        frames = {size: render_badge(key, size) for size in ICO_SIZES}
        frame_cache[key] = frames

    # App / executable icon: branded idle mark.
    write_ico(APP_ICON_PATH, [frame_cache["idle"][s] for s in ICO_SIZES], ICO_SIZES)

    # Tray icons: one per state.
    for key in STATE_ORDER:
        write_ico(TRAY_DIR / ("tray-%s.ico" % key), [frame_cache[key][s] for s in ICO_SIZES], ICO_SIZES)

    # Contact sheet and README.
    preview = build_preview()
    preview.save(PREVIEW_PATH, format="PNG", optimize=True)
    README_PATH.write_text(build_readme(), encoding="utf-8")


def _print_summary(messages: Sequence[str]) -> None:
    rows: List[Tuple[str, str]] = [
        ("assets/brand-mark.png", "256x256 RGBA PNG (primary brand mark)"),
        ("assets/tally-backup.ico", "9 frames: 16 20 24 32 40 48 64 128 256 (idle / blue)"),
    ]
    for key in STATE_ORDER:
        rows.append(
            (
                "assets/tray/tray-%s.ico" % key,
                "9 frames: 16 20 24 32 40 48 64 128 256 (%s %s)"
                % (key, hex_of(STATES[key]["base"])),  # type: ignore[arg-type]
            )
        )
    rows.extend(
        [
            ("assets/brand-preview.png", "%dx%d contact sheet" % (PREVIEW_W, PREVIEW_H)),
            ("assets/README.md", "asset guide and palette reference"),
        ]
    )
    print("Tally Backup brand assets generated")
    for name, description in rows:
        print("  %-32s %s" % (name, description))
    print("Verification:")
    for line in messages:
        print("  OK  " + line)


def main() -> int:
    try:
        generate()
        messages = verify_outputs()
        _print_summary(messages)
        return 0
    except Exception as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
