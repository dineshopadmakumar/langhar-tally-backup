# Tally Backup — brand & tray icon assets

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
| `idle` | `#2563EB` | `#1D4ED8` | Cloud + upward arrow (brand mark) | Waiting for the next backup |
| `running` | `#D97706` | `#B45309` | Two opposing sync arrows | Backup or sync is in progress |
| `ok` | `#16A34A` | `#15803D` | Check mark | Last backup completed successfully |
| `error` | `#DC2626` | `#B91C1C` | Exclamation mark | Backup failed or needs attention |
| `paused` | `#6B7280` | `#4B5563` | Two pause bars | Scheduled backups are paused |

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
