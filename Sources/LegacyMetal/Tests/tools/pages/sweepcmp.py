# sweepcmp.py <cpu dir> <gpu dir> [<second cpu dir>] [<how many to list>]: pages whose pictures differ by more than edge smoothing. A pixel counts when no pixel around it (3x3) in the other picture is close.
import sys,os,numpy as np
from PIL import Image
from concurrent.futures import ProcessPoolExecutor
def load(p): return np.asarray(Image.open(p).convert('RGB')).astype(np.int16)
def near(a,b,tol):  # is each pixel of a close to one of b's 3x3 around it
    ok=np.zeros(a.shape[:2],bool); p=np.pad(b,((1,1),(1,1),(0,0)),mode='edge'); h,w=a.shape[:2]
    for y in range(3):
        for x in range(3): ok|=abs(a-p[y:y+h,x:x+w]).max(2)<=tol
    return ok
def one(j):
    f,A,B,C=j
    try: a,b=load(A+'/'+f),load(B+'/'+f)
    except Exception as e: return f,None
    if a.shape!=b.shape: return f,(9e9,0,0,0)
    d=abs(a-b).max(2); n=0
    if d.max()>24: n=int((~(near(a,b,24)&near(b,a,24))).sum())
    noisy=0
    if C and os.path.exists(C+'/'+f): c=load(C+'/'+f); noisy=int((abs(a-c).max(2)>8).sum()) if c.shape==a.shape else 1
    return f,(n,int((d>64).sum()),int(d.max()),noisy)
if __name__=='__main__':
    A,B=sys.argv[1:3]; C=sys.argv[3] if len(sys.argv)>3 and os.path.isdir(sys.argv[3]) else None; k=int(sys.argv[-1]) if sys.argv[-1].isdigit() else 25
    fs=sorted(set(os.listdir(A))&set(os.listdir(B)))
    with ProcessPoolExecutor(6) as e: r=[x for x in e.map(one,[(f,A,B,C) for f in fs],chunksize=16) if x[1]]
    same=sum(1 for x in r if x[1][2]==0); print(len(r),'pages compared,',same,'identical,',sum(1 for x in r if 0<x[1][2]<=24),'within 24 levels,',sum(1 for x in r if x[1][2]>24 and x[1][0]==0),'only edges,',sum(1 for x in r if x[1][3]),'also differ between two CPU runs')
    b=sorted([x for x in r if x[1][0] and not x[1][3]],key=lambda x:-x[1][0]); print(len(b),'pages with real differences:')
    for f,(n,big,m,_) in b[:k]: print('%7d px, >64: %6d, largest %3d  %s'%(n,big,m,f))
