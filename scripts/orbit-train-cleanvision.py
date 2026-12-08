import torch, numpy as np, io, json, sys
from PIL import Image
from scipy.ndimage import gaussian_filter
from torch import nn
from torch.nn import functional as F

torch.manual_seed(42); torch.set_num_threads(2)
SIZE=128

def data(seed,n):
 rng=np.random.default_rng(seed); yy,xx=np.mgrid[:SIZE,:SIZE]; clean=[]; degraded=[]
 for i in range(n):
  a=np.full((SIZE,SIZE),rng.uniform(.25,.75))
  for j in range(7):
   t=rng.uniform(0,2*np.pi); fr=rng.uniform(.025,.33)
   a+=rng.uniform(.015,.13)*np.sin(2*np.pi*fr*(xx*np.cos(t)+yy*np.sin(t))+rng.uniform(0,2*np.pi))
  for j in range(6):
   t=rng.uniform(0,2*np.pi); a+=rng.uniform(-.24,.24)*(np.cos(t)*(xx-SIZE/2)+np.sin(t)*(yy-SIZE/2)>rng.uniform(-SIZE*.45,SIZE*.45))
  a=np.clip(a,0,1); d=gaussian_filter(a,rng.uniform(.15,.95)); d=np.clip(d+rng.normal(0,rng.uniform(0,.012),d.shape),0,1)
  b=io.BytesIO(); Image.fromarray(np.uint8(np.round(d*255))).save(b,format='JPEG',quality=int(rng.integers(25,86))); b.seek(0); d=np.asarray(Image.open(b),dtype=np.float32)/255
  clean.append(a); degraded.append(d)
 return torch.tensor(np.asarray(degraded),dtype=torch.float32)[:,None],torch.tensor(np.asarray(clean),dtype=torch.float32)[:,None]

def main():
 x,y=data(503,100); tx,ty=data(991,24)
 model=nn.Sequential(nn.Conv2d(1,8,3,padding=1),nn.ReLU(),nn.Conv2d(8,1,3,padding=1))
 opt=torch.optim.Adam(model.parameters(),lr=.004)
 for i in range(350):
  ids=torch.randint(0,len(x),(6,)); a=x[ids]; b=y[ids]; p=model(a)
  loss=F.mse_loss(p[:,:,2:-2,2:-2],(b-a)[:,:,2:-2,2:-2]*16)
  opt.zero_grad(); loss.backward(); opt.step()
 with torch.no_grad():
  def crop(t): return t[:,:,2:-2,2:-2]
  def bound(a,d):
   lo=-F.max_pool2d(-a,3,1,1); hi=F.max_pool2d(a,3,1,1)
   return torch.minimum(torch.maximum(a+d.clamp(-6/255,6/255),lo),hi).clamp(0,1)
  restored=bound(tx,model(tx)/16)
  baseline=F.mse_loss(crop(tx),crop(ty)).item(); improved=F.mse_loss(crop(restored),crop(ty)).item()
  # Deterministic two-dimensional input for the app's numerical parity test.
  yy,xx=np.mgrid[:SIZE,:SIZE]; probe=((xx*17+yy*13+(xx*yy)%31)%251).astype(np.float32)/250
  expected=model(torch.from_numpy(probe)[None,None])[0,0].numpy()
  points=[(0,0),(1,3),(7,19),(31,31),(49,13),(63,63),(77,92),(100,7),(126,126),(127,127)]
  report={'model':'CleanVision CNN v1','shape':[1,SIZE,SIZE],'parameters':sum(p.numel() for p in model.parameters()),'train_images':100,'test_images':24,'test_pixels':24*(SIZE-4)**2,'baseline_mse':baseline,'model_mse':improved,'mse_reduction_percent':(1-improved/baseline)*100,'baseline_psnr':-10*np.log10(baseline),'model_psnr':-10*np.log10(improved),'seed':42,'train_seed':503,'test_seed':991,'weights':[p.detach().numpy().tolist() for p in model.parameters()],'probe':[{'y':i,'x':j,'expected':float(expected[i,j])} for i,j in points]}
  with open(sys.argv[1] if len(sys.argv)>1 else 'orbit-cleanvision-v1-retrained.json','w') as f: json.dump(report,f,indent=2)
  print({k:v for k,v in report.items() if k not in ('weights','probe')})
if __name__=='__main__': main()
