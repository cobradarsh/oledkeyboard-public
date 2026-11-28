"""Draw the Settings icon (black rounded square, colored keyboard) at 1x/2x/3x.
usage: python make_icons.py <output dir>"""
import sys, os
from PIL import Image, ImageDraw

def icon(px):
    S = 512
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle([0, 0, S - 1, S - 1], radius=int(S * 0.225), fill=(0, 0, 0, 255),
                        outline=(58, 58, 60, 255), width=10)
    cyan = (100, 210, 255, 255)
    kw, kh, gap = 32, 46, 9
    rows = [(10, 0), (9, (kw + gap) // 2), (7, kw + gap)]
    top = 150
    for r, (n, inset) in enumerate(rows):
        total = n * kw + (n - 1) * gap
        x0 = (S - total) // 2
        y = top + r * (kh + gap)
        for i in range(n):
            x = x0 + i * (kw + gap)
            d.rounded_rectangle([x, y, x + kw, y + kh], radius=9, outline=cyan, width=8)
    y = top + 3 * (kh + gap)
    d.rounded_rectangle([S // 2 - 100, y, S // 2 + 100, y + kh], radius=10, outline=cyan, width=8)
    return img.resize((px, px), Image.LANCZOS)

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
for name, px in (("icon.png", 29), ("icon@2x.png", 58), ("icon@3x.png", 87)):
    icon(px).save(os.path.join(out, name))
    print("wrote", name, px)
