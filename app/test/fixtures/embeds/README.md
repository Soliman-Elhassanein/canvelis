# Clean image fixtures

Run these commands here with ImageMagick 7.1.2-34 and Python 3. All images
use generated colors. The PNGs omit ancillary chunks. The JPEG uses baseline
encoding and the last step removes the encoder's JFIF header.

```sh
mkdir -p clean
magick -size 64x48 gradient:'#17416c-#efae48' -strip -define png:exclude-chunk=all PNG24:clean/opaque.png
magick clean/opaque.png -strip -interlace none -quality 85 clean/baseline.jpg
magick -size 64x48 xc:none -fill '#17416c80' -draw 'rectangle 8,8 55,39' -strip -define png:exclude-chunk=all PNG32:clean/transparent.png
magick -size 1x1 xc:'#17416c' -strip -define png:exclude-chunk=all PNG24:clean/1x1.png
magick -size 100x10000 xc:'#efae48' -strip -define png:exclude-chunk=all PNG24:clean/tall.png
python3 - <<'PY'
from pathlib import Path
path = Path('clean/baseline.jpg')
data = path.read_bytes()
if data[2:4] == bytes.fromhex('ffe0') and data[6:10] == b'JFIF':
    path.write_bytes(data[:2] + data[4 + int.from_bytes(data[4:6], 'big'):])
PY
```

## Intake fixtures

The four quadrants in `intake/corners.png` and `corners.jpg` are red, green,
blue and yellow in reading order. The tests insert orientation tags into
these 64 × 48 images. ImageMagick generated the matching CMYK JPEG.

The synthetic v2 profiles use a Display P3 matrix with sampled transfer curves
for RGB and a two-point grid on each of four input channels for the CMYK
lookup table. Device fields and descriptive tags contain `CNVL` markers.
The P3 JPEG uses the baseline gradient so a color shift is visible away from
saturated primaries. The device PNG wraps the raw P3 profile in a compressed
iCCP chunk with a marked name and adds a marked text chunk. The broken
JPEG profile contains text in place of a valid header.

## Rejected files

The names in `bad/` start with the expected intake outcome. The malformed
PNG and JPEG files use the generated clean gradient as their source. The
oversize cases change only the dimensions in the header, so the files stay
small. The unsupported cases use format signatures or small examples with
no personal data.
