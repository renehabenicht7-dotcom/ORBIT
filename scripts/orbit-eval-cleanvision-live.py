import json, io, torch, numpy as np
from PIL import Image
from scipy.ndimage import gaussian_filter
from torch import nn
from torch.nn import functional as F
import sys
from pathlib import Path
report=json.loads(Path(sys.argv[1]).read_text() if len(sys.argv)>1 else Path('scripts/orbit-cleanvision-v1.json').read_text())
torch.set_num_threads(2)
model=nn.Sequential(nn.Conv2d(1,8,3,padding=1),nn.ReLU(),nn.Conv2d(8,1,3,padding=1))
with torch.no_grad():
 for p,w in zip(model.parameters(),report['weights']):p.copy_(torch.tensor(w))
model.eval()
rng=np.random.default_rng(8149); H,W=1080,1920; yy,xx=np.mgrid[:H,:W].astype(np.float32); base=out=0.; records=[]
with torch.no_grad():
 for i in range(8):
  a=np.full((H,W),rng.uniform(.25,.75),np.float32)
  for j in range(7):
   t=rng.uniform(0,2*np.pi); fr=rng.uniform(.005,.33); a+=rng.uniform(.015,.13)*np.sin(2*np.pi*fr*(xx*np.cos(t)+yy*np.sin(t))+rng.uniform(0,2*np.pi))
  for j in range(6):
   t=rng.uniform(0,2*np.pi); a+=rng.uniform(-.24,.24)*(np.cos(t)*(xx-W/2)+np.sin(t)*(yy-H/2)>rng.uniform(-H*.45,H*.45))
  a=np.clip(a,0,1); d=gaussian_filter(a,rng.uniform(.15,.95)); d=np.clip(d+rng.normal(0,rng.uniform(0,.012),d.shape),0,1)
  buf=io.BytesIO(); Image.fromarray(np.uint8(np.round(d*255))).save(buf,format='JPEG',quality=int(rng.integers(25,86)));buf.seek(0);d=np.asarray(Image.open(buf),dtype=np.float32)/255
  x=torch.from_numpy(d)[None,None]; y=torch.from_numpy(a)[None,None]
  low=F.interpolate(x,size=(360,640),mode='area')
  residual=(model(low)/16).clamp(-4/255,4/255)
  edge=torch.minimum(torch.minimum(torch.arange(640),639-torch.arange(640))[None,:],torch.minimum(torch.arange(360),359-torch.arange(360))[:,None]).clamp(0,3)/3
  residual=F.interpolate(residual*edge,size=(H,W),mode='bilinear',align_corners=False)
  dx=(x-F.pad(x[:,:,:,:-1],(1,0,0,0),mode='replicate')).abs();dy=(x-F.pad(x[:,:,:-1,:],(0,0,1,0),mode='replicate')).abs(); q=((torch.maximum(dx,dy)-.018)/(.075-.018)).clamp(0,1); gate=1-q*q*(3-2*q)
  pred=(x+residual*.35*gate).clamp(0,1)
  b=F.mse_loss(x,y).item(); p=F.mse_loss(pred,y).item();base+=b;out+=p;records.append({'baseline':b,'corrected':p,'percent':(1-p/b)*100})
 print(json.dumps({'test_images':8,'source_shape':[1080,1920],'model_shape':[360,640],'baseline_mse':base/8,'corrected_mse':out/8,'improvement_percent':(1-out/base)*100,'per_image':records},indent=2))
