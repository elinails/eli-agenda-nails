from PIL import Image
import os

# GADU Turnos · genera iconos PWA desde el wordmark provisto.
# Uso: python generate_icons.py
SRC = "favicon web.png"
BG = (247, 244, 238, 255)

ICONS = [
    ("favicon-16.png", 16, 0.92),
    ("favicon-32.png", 32, 0.92),
    ("apple-touch-icon.png", 180, 0.86),
    ("icon-192.png", 192, 0.86),
    ("icon-512.png", 512, 0.86),
    ("icon-maskable-512.png", 512, 0.72),
]

if not os.path.exists(SRC):
    raise SystemExit('ERROR: no existe "favicon web.png".')

img = Image.open(SRC).convert("RGBA")
# Recorta el aire transparente del wordmark.
bbox = img.getbbox()
if bbox:
    img = img.crop(bbox)

for name, size, content in ICONS:
    target = max(4, round(size * content))
    logo = img.copy()
    logo.thumbnail((target, target), Image.LANCZOS)
    canvas = Image.new("RGBA", (size, size), BG)
    left = (size - logo.width) // 2
    top = (size - logo.height) // 2
    canvas.alpha_composite(logo, (left, top))
    canvas.convert("RGB").save(name, "PNG", optimize=True)
    print(f"✓ {name}: {size}x{size}")
