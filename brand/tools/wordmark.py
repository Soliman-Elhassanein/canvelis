"""Writes brand/wordmark.svg: "Canvelis" in Instrument Serif as outlines, with a pen-tip red dot
over a dotless i. Run from the repository root: uv run --with fonttools python brand/tools/wordmark.py
The dot's size and height match the app's Wordmark widget (app/lib/theme/wordmark.dart)."""
from pathlib import Path

from fontTools.pens.boundsPen import BoundsPen
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
from fontTools.ttLib import TTFont

ROOT = Path(__file__).resolve().parents[2]
FONT = ROOT / "app/assets/fonts/InstrumentSerif-Regular.ttf"
OUT = ROOT / "brand/wordmark.svg"
INK = "#1B2340"
PEN_TIP = "#E4532F"
DOT_CENTER_EM = 0.655  # above the baseline
DOT_DIAMETER_EM = 0.15
TRACKING_EM = -0.01

font = TTFont(FONT)
upm = font["head"].unitsPerEm
cmap = font.getBestCmap()
glyphs = font.getGlyphSet()
hmtx = font["hmtx"]

pen = SVGPathPen(glyphs)
x = 0.0
dot_x = None
for ch in "Canvelıs":
    name = cmap[ord(ch)]
    if ch == "ı":
        bounds = BoundsPen(glyphs)
        glyphs[name].draw(bounds)
        dot_x = x + (bounds.bounds[0] + bounds.bounds[2]) / 2
    # flip y so the SVG's y axis points down, baseline at y = 0
    glyphs[name].draw(TransformPen(pen, (1, 0, 0, -1, x, 0)))
    x += hmtx[name][0] + TRACKING_EM * upm

ascent = font["hhea"].ascent
descent = font["hhea"].descent
width = x - TRACKING_EM * upm
radius = DOT_DIAMETER_EM * upm / 2
OUT.write_text(
    f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 {-ascent} {width:.0f} {ascent - descent}" '
    f'height="64">\n'
    f"  <title>Canvelis</title>\n"
    f'  <path fill="{INK}" d="{pen.getCommands()}"/>\n'
    f'  <circle cx="{dot_x:.1f}" cy="{-DOT_CENTER_EM * upm:.1f}" r="{radius:.1f}" fill="{PEN_TIP}"/>\n'
    f"</svg>\n"
)
print(f"wrote {OUT.relative_to(ROOT)}")
