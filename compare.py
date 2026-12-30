# compare.py <folder a> <folder b> <sheet.png>: difference of every picture both folders have, and a sheet of a, b and the difference x 8
import os, sys
from PIL import Image, ImageChops, ImageDraw
a, b, out = sys.argv[1:4]
names = sorted(n for n in os.listdir(a) if n.endswith('.png') and os.path.exists(os.path.join(b, n)))
w, h = 426, 266
sheet = Image.new('RGB', (3 * w, h * max(1, len(names))))
for i, n in enumerate(names):
    x, y = (Image.open(os.path.join(d, n)).convert('RGB') for d in (a, b))
    if x.size != y.size: print(n, 'sizes differ', x.size, y.size); continue
    d = ImageChops.difference(x, y); m = [max(p) for p in d.getdata()]
    print('%-20s max %3d  mean %.2f  over 16: %d of %d' % (n[:-4], max(m), sum(m) / len(m), sum(v > 16 for v in m), len(m)))
    for k, t in enumerate((x, y, d.point(lambda v: min(255, v * 8)))):
        t = t.resize((w, h)); ImageDraw.Draw(t).text((6, 6), n[:-4], fill=(255, 255, 0)); sheet.paste(t, (k * w, i * h))
sheet.save(out)
