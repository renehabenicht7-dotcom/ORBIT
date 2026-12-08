#!/usr/bin/env python3
"""CPU reference for the Metal matcher and midpoint (not a GPU test)."""
import random, math
W,H=96,64
C,R=(W+7)//8,(H+7)//8

def img(dx=0,dy=0):
 return [(32+((max(0,x-dx)*73+max(0,y-dy)*151+max(0,x-dx)*max(0,y-dy)*19)&255)*3//4)/255 for y in range(H) for x in range(W)]
def match(a,b):
 result=[(0,0,0)]*(C*R)
 for by in range(R):
  for bx in range(C):
   ox,oy=bx*8,by*8
   if min(ox,oy)<6 or ox+13>=W or oy+13>=H:continue
   points=[(oy+y*2+1)*W+ox+x*2+1 for y in range(4) for x in range(4)]
   s=[a[i] for i in points]
   if max(s)-min(s)<.06:continue
   best=second=1e9; delta=(0,0)
   for dy in range(-6,7):
    for dx in range(-6,7):
     cost=sum(abs(v-b[i+dy*W+dx]) for i,v in zip(points,s))/16
     if cost<best:second,best,delta=best,cost,(dx,dy)
     elif cost<second:second=cost
   if best<=.065 and second-best>=.009 and max(map(abs,delta))<6:result[by*C+bx]=(*delta,min(1,(second-best)/.04))
 return result

def bilinear(img,x,y):
 x=max(0,min(W-1,x));y=max(0,min(H-1,y));ix=int(x);iy=int(y);u=x-ix;v=y-iy
 return (1-v)*((1-u)*img[iy*W+ix]+u*img[iy*W+min(ix+1,W-1)])+v*((1-u)*img[min(iy+1,H-1)*W+ix]+u*img[min(iy+1,H-1)*W+min(ix+1,W-1)])
def midpoint(a,b,f,r,protect_hud=False):
 out=[]
 for y in range(H):
  for x in range(W):
   dx,dy,c=f[y//8*C+x//8];rx,ry,rc=r[max(0,min(R-1,math.floor((y+.5+dy)/8)))*C+max(0,min(C-1,math.floor((x+.5+dx)/8)))]
   va,vb=bilinear(a,x-dx/2,y-dy/2),bilinear(b,x+dx/2,y+dy/2)
   u,v=(x+.5)/W,(y+.5)/H
   hud=protect_hud and ((u<.30 and v>.70) or (u>.70 and v<.23) or (u<.30 and v<.20) or (u>.72 and v>.77))
   out.append((va+vb)/2 if not hud and c>0 and rc>0 and math.hypot(dx+rx,dy+ry)<=1.5 and abs(va-vb)<.075 else b[y*W+x])
 return out

a,b=img(),img(4,2);f,r=match(a,b),match(b,a);valid=[v for v in f if v[2]>0];assert len(valid)>=40 and all(v[:2]==(4,2) for v in valid)
mid=midpoint(a,b,f,r);truth=img(2,1);inside=[y*W+x for y in range(16,H-16) for x in range(16,W-16)];mse=lambda p: sum((p[i]-truth[i])**2 for i in inside)/len(inside)
assert mse(mid)<mse(b)*.5
assert not any(v[2] for v in match([.5]*(W*H),[.5]*(W*H)))
rng=random.Random(42);cut=[rng.random() for _ in a];fc=match(a,cut);assert not any(v[2] for v in fc);assert midpoint(a,cut,fc,match(cut,a))==cut
assert not any(v[2] for v in match(a,img(6,0))) # search boundary rejected
print(f'Motion CPU reference: {len(valid)} correct vectors; MSE {mse(mid):.6f} vs {mse(b):.6f}; flat, cut, boundary fallback passed.')

protected=midpoint(a,b,f,r,True)
mask=[i for i in range(W*H) if ((i%W+.5)/W<.30 and (i//W+.5)/H>.70) or ((i%W+.5)/W>.70 and (i//W+.5)/H<.23) or ((i%W+.5)/W<.30 and (i//W+.5)/H<.20) or ((i%W+.5)/W>.72 and (i//W+.5)/H>.77)]
assert all(protected[i]==b[i] for i in mask)
assert all(protected[i]==mid[i] for i in set(range(W*H))-set(mask))
assert protected!=mid
print(f'Motion HUD CPU reference: {len(mask)} protected pixels unchanged; unprotected region equals original algorithm.')
