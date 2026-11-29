# Store art for the Cobalt source: 300px icon + 789x444 Sileo banner (same layout as the other Cobalt banners).
import sys
from PIL import Image, ImageDraw, ImageFilter, ImageFont
src, assets = sys.argv[1], sys.argv[2]
img = Image.open(src).convert("RGB")
img.resize((300, 300), Image.LANCZOS).save(f"{assets}/icon_com.mymculture.shelf.png")
W, H = 789, 444
b = Image.new("RGB", (W, H)); bp = b.load()
for y in range(H):
    for x in range(W):
        t = (x / W) * 0.4 + (1 - y / H) * 0.6
        bp[x, y] = (int(16 + 26 * t), int(28 + 40 * t), int(90 + 80 * t))
b = b.convert("RGBA")
ic = img.resize((200, 200), Image.LANCZOS)
mask = Image.new("L", (200, 200), 0)
ImageDraw.Draw(mask).rounded_rectangle((0, 0, 199, 199), radius=46, fill=255)
sh = Image.new("RGBA", (W, H), (0, 0, 0, 0))
ImageDraw.Draw(sh).rounded_rectangle((56, 130, 256, 330), radius=46, fill=(0, 0, 0, 130))
b = Image.alpha_composite(b, sh.filter(ImageFilter.GaussianBlur(14)))
b.paste(ic, (56, 122), mask)
d = ImageDraw.Draw(b)
F = "/usr/share/fonts/opentype/inter/"
d.text((300, 133), "UTILITY", font=ImageFont.truetype(F + "Inter-Bold.otf", 20), fill=(140, 180, 255))
d.text((298, 160), "Shelf", font=ImageFont.truetype(F + "Inter-Bold.otf", 64), fill=(255, 255, 255))
small = ImageFont.truetype(F + "Inter-Regular.otf", 23)
d.text((300, 250), "Your own decrypted App Store.", font=small, fill=(205, 218, 255))
d.text((300, 284), "Stocked by your iPad.", font=small, fill=(205, 218, 255))
b.convert("RGB").save(f"{assets}/banner_com.mymculture.shelf.png")
