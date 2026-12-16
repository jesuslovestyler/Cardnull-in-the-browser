#!/usr/bin/env python3
"""Generate og-image.png (1200x630, palette-quantized, light) beside this script."""
import os
from PIL import Image, ImageDraw, ImageFont

W, H = 1200, 630
img = Image.new("RGB", (W, H), (18, 32, 24))
d = ImageDraw.Draw(img)

def font(bold, size):
    for base in ("/usr/share/fonts/truetype/dejavu",):
        p = os.path.join(base, "DejaVuSerif-Bold.ttf" if bold else "DejaVuSerif.ttf")
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()

f_title = font(True, 78)
f_sub = font(False, 34)
f_small = font(False, 27)
CREAM = (252, 242, 213); RED = (200, 44, 44); GOLD = (217, 174, 95)

cx, cy = 235, 300
d.ellipse([cx-105, cy-105, cx+105, cy+105], fill=RED)
d.polygon([(cx-28, cy-90), (cx+14, cy-180), (cx+52, cy-85)], fill=RED)
d.polygon([(cx+90, cy-14), (cx+155, cy+8), (cx+90, cy+30)], fill=GOLD)
d.ellipse([cx+26, cy-45, cx+54, cy-17], fill=(20, 20, 20))
d.rectangle([0, H-14, W, H], fill=GOLD)

d.text((430, 175), "Cardinal", font=f_title, fill=CREAM)
d.text((430, 272), "in the Browser", font=f_title, fill=CREAM)
d.text((430, 400), "The real Cardnull OS 2, booting", font=f_sub, fill=GOLD)
d.text((430, 448), "in your browser.", font=f_sub, fill=GOLD)
d.text((430, 520), "Nothing to install \u2014 the computer is the page.", font=f_small, fill=CREAM)

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "og-image.png")
img = img.quantize(colors=128, method=Image.MEDIANCUT).convert("RGB")
img.save(out, optimize=True)
print(out, os.path.getsize(out), "bytes")
