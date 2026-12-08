import numpy as np, json, io
from PIL import Image
from scipy.ndimage import gaussian_filter

def data(seed, n):
 r=np.random.default_rng(seed); yy,xx=np.mgrid[:80,:80]; X=[]; Y=[]; C=[]; LO=[]; HI=[]
 for i in range(n):
  a=np.full((80,80), r.uniform(.25,.75));
  for j in range(5):
   theta=r.uniform(0,6.283); freq=r.uniform(.025,.25); a+=r.uniform(.015,.13)*np.sin(2*np.pi*freq*(xx*np.cos(theta)+yy*np.sin(theta))+r.uniform(0,6.283))
  for j in range(5):
   theta=r.uniform(0,6.283); a+=r.uniform(-.24,.24)*(np.cos(theta)*(xx-40)+np.sin(theta)*(yy-40)>r.uniform(-35,35))
  a=np.clip(a,0,1); d=gaussian_filter(a,r.uniform(.15,.95)); d=np.clip(d+r.normal(0,r.uniform(0,.012),d.shape),0,1)
  b=io.BytesIO(); Image.fromarray(np.uint8(np.round(d*255))).save(b,format='JPEG',quality=int(r.integers(25,86))); b.seek(0); d=np.asarray(Image.open(b),dtype=np.float32)/255
  c=d[1:-1,1:-1]; ns=np.stack([d[:-2,1:-1],d[2:,1:-1],d[1:-1,:-2],d[1:-1,2:]],-1); lo=np.minimum(c,ns.min(-1)); hi=np.maximum(c,ns.max(-1));
  f=np.stack([c-.5, (ns.mean(-1)-c)*4,(lo-c)*4,(hi-c)*4,abs(abs(ns[:,:,0]-ns[:,:,1])-abs(ns[:,:,2]-ns[:,:,3]))*4],-1)
  X.append(f.reshape(-1,5)); Y.append(a[1:-1,1:-1].ravel()); C.append(c.ravel()); LO.append(lo.ravel()); HI.append(hi.ravel())
 return [np.concatenate(t).astype(np.float32) for t in (X,Y,C,LO,HI)]
x,y,c,lo,hi=data(412,100); tx,ty,tc,tl,th=data(913,25)
r=np.random.default_rng(42); W=r.normal(0,.25,(5,8)).astype('f'); B=np.zeros(8,'f'); V=r.normal(0,.15,8).astype('f'); b=np.zeros(1,'f'); params=[W,B,V,b]; m=[np.zeros_like(p) for p in params]; v=[np.zeros_like(p) for p in params]
for i in range(1,1801):
 idx=r.integers(0,len(x),1024); z=x[idx]@W+B; h=np.maximum(z,0); pred=h@V+b; target=(y[idx]-c[idx])*16; g=(pred-target)*2/len(idx); dz=g[:,None]*V[None,:]*(z>0); grads=[x[idx].T@dz,dz.sum(0),h.T@g,np.array([g.sum()])]
 for p,mm,vv,gg in zip(params,m,v,grads):
  mm[:]=.9*mm+.1*gg; vv[:]=.999*vv+.001*gg**2; p-=.002*(mm/(1-.9**i))/(np.sqrt(vv/(1-.999**i))+1e-8)
raw=np.maximum(tx@W+B,0)@V+b; delta=np.clip(raw/16,-6/255,6/255); out=np.clip(tc+delta,tl,th); baseline=np.mean((tc-ty)**2); model=np.mean((out-ty)**2)
print('held-out synthetic pixels',len(ty),'baseline MSE',baseline,'model MSE',model,'PSNR',-10*np.log10(baseline),-10*np.log10(model),'improvement %',(1-model/baseline)*100)
weights={'W':W.tolist(),'B':B.tolist(),'V':V.tolist(),'b':float(b[0]),'samples':len(ty),'baseline_mse':float(baseline),'model_mse':float(model),'train_seed':412,'test_seed':913}
json.dump(weights,open('orbit_weights_retrained.json','w'))
