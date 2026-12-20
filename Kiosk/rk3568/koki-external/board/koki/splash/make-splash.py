#!/usr/bin/env python3
"""Make the KoKi boot splash assets from Kiosk/image/splash.webp.

The source is black line art on white; the splash is its negative (white on
black), so it sits on a black screen. Outputs, next to this script:

  splash-2160.ppm.gz   inverted, 90 % of a 2160-line screen, for fbsplash
  splash-1080.ppm.gz   the same for a 1080-line screen

busybox fbsplash cannot scale and reads only binary PPM, so S00splash picks
the largest one that fits the framebuffer. post-build.sh unpacks them.
Needs Pillow. Run again after changing the source image, then commit.
"""
import gzip
import io
import os
import sys

from PIL import Image, ImageOps

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "..", "..", "..", "..", "image", "splash.webp")
FILL = 0.9                      # share of the screen height the image takes


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else SRC
    img = Image.open(src)
    if img.mode in ("RGBA", "LA", "P"):
        bg = Image.new("RGBA", img.size, "white")   # transparent = paper
        img = Image.alpha_composite(bg, img.convert("RGBA"))
    neg = ImageOps.invert(img.convert("L"))

    for lines in (2160, 1080):
        h = round(lines * FILL)
        w = round(neg.width * h / neg.height)
        scaled = neg.resize((w, h), Image.LANCZOS).convert("RGB")
        buf = io.BytesIO()
        scaled.save(buf, "PPM")
        out = os.path.join(HERE, f"splash-{lines}.ppm.gz")
        with open(out, "wb") as f:
            # mtime=0: the same image gives the same bytes
            with gzip.GzipFile(fileobj=f, mode="wb", compresslevel=9, mtime=0) as gz:
                gz.write(buf.getvalue())
        print(f"{out}: {w}x{h}")


if __name__ == "__main__":
    main()
