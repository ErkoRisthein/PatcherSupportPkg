# sheet.py <out.png> <cpu dir> <gpu dir> <page...>: for each page the area that differs, enlarged: CPU | GPU | difference x3
import sys,numpy as np
from PIL import Image,ImageDraw
out,A,B,*pages=sys.argv[1:]; rows=[]; W=420
for f in pages:
    a,b=[Image.open(d+'/'+f).convert('RGB') for d in (A,B)]; d=abs(np.asarray(a).astype(int)-np.asarray(b).astype(int)).max(2); ys,xs=np.where(d>24)
    if not len(ys): continue
    x0,x1,y0,y1=xs.min(),xs.max(),ys.min(),ys.max(); cx,cy=(x0+x1)//2,(y0+y1)//2; s=max(x1-x0,int((y1-y0)*1.4),60)+20; h=int(s/1.4); box=(cx-s//2,cy-h//2,cx+s//2,cy+h//2)
    D=Image.fromarray(np.clip(d*3,0,255).astype('uint8')).convert('RGB'); r=Image.new('RGB',(W*3+20,int(W/1.4)+18),'#446')
    for i,p in enumerate((a,b,D)): r.paste(p.crop(box).resize((W,int(W/1.4)),Image.NEAREST),(i*(W+10),18))
    ImageDraw.Draw(r).text((4,3),f[:-4]+'  area %d px wide'%s,fill='white'); rows.append(r)
o=Image.new('RGB',(rows[0].width,sum(r.height for r in rows))); y=0
for r in rows: o.paste(r,(0,y)); y+=r.height
o.save(out)
