# compare.py <a.png> <b.png> <out.png>: how much two pictures differ, and by section of page.html
import sys,numpy as np
from PIL import Image
a,b=[np.asarray(Image.open(p).convert('RGB')).astype(int) for p in sys.argv[1:3]]; h,w=min(a.shape[0],b.shape[0]),min(a.shape[1],b.shape[1]); print(a.shape,b.shape); d=abs(a[:h,:w]-b[:h,:w]).max(2)
print('pixels different %.2f%%, by more than 16: %.3f%%, more than 64: %.3f%%, largest %d'%(100*(d>0).mean(),100*(d>16).mean(),100*(d>64).mean(),d.max()))
s=w/1200 if w%1200==0 else w/round(w/1200)/1200; k=int(sys.argv[4]) if len(sys.argv)>4 else 2; cw,ch=298*k,218*k; r=[]
for y in range(0,h-ch//2,ch):
    for x in range(0,w-cw//2,cw): c=d[y:y+ch,x:x+cw]; r.append(((c>64).mean()*100,(c>16).mean()*100,c.max(),y//ch,x//cw))
for t in sorted(r,reverse=True)[:8]: print('row %d column %d: >64 %.2f%%, >16 %.2f%%, largest %d'%(t[3],t[4],t[0],t[1],t[2]))
Image.fromarray(np.clip(d*3,0,255).astype('uint8')).save(sys.argv[3])
