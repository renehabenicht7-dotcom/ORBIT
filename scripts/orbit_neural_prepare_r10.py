#!/usr/bin/env python3
"""R10 build-time verified ArtCNN asset preparation. No runtime network access.
Usage: python3 orbit_neural_prepare_r10.py OUTPUT_DIRECTORY [--cache CACHE]
Run on build host before packaging; output contains original ONNX and license.
Conversion and app integration are deliberately separate gates.
"""
import argparse, hashlib, json, pathlib, tempfile, urllib.request
TAG='v1.6.2'
ROOT='https://github.com/Artoriuz/ArtCNN/releases/download/'+TAG+'/'
LICENSE_SHA256='285055c4b8b8bcb891685ca9cc6047baf25a8c1cf56e8ab2cbcdecaea0437c0b'
MODELS={
 'ArtCNN_C4F16.onnx':'7a6436299b8c757dbb7084ac39a25c310db1941133e73d1ee3e74c8b3bddc1ca',
 'ArtCNN_C4F16_DS.onnx':'efe94e2d6c3463d1cb95087fa71149a39bf7f00c095631e902bcb1b563afbfba',
 'ArtCNN_C4F32.onnx':'b1a1130469a0538d4484fc3d6ca39854ef3906a3a01df8799997b6ed0408f6ea'}
def verify(data,digest):
 if hashlib.sha256(data).hexdigest()!=digest: raise ValueError('SHA-256 mismatch')
 return data
def fetch(url,limit):
 with urllib.request.urlopen(url,timeout=30) as r:
  data=r.read(limit+1)
 if len(data)>limit: raise ValueError('Oversized asset')
 return data
def prepare(out,cache):
 if out.exists(): raise FileExistsError(out)
 out.parent.mkdir(parents=True,exist_ok=True)
 with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
  stage=pathlib.Path(tmp)/'assets'; stage.mkdir()
  for name,digest in MODELS.items():
   p=cache/name if cache else None
   data=p.read_bytes() if p and p.is_file() else fetch(ROOT+name,1024*1024)
   (stage/name).write_bytes(verify(data,digest))
  license=verify(fetch('https://raw.githubusercontent.com/Artoriuz/ArtCNN/'+TAG+'/LICENSE',65536),LICENSE_SHA256)
  if b'MIT License' not in license or b'Permission is hereby granted' not in license: raise ValueError('Unexpected license')
  (stage/'LICENSE-ArtCNN.txt').write_bytes(license)
  (stage/'manifest.json').write_text(json.dumps({'version':TAG,'source':ROOT,'sha256':MODELS,'license_sha256':hashlib.sha256(license).hexdigest(),'live_enabled':False},indent=2)+'\n')
  stage.rename(out)
def main():
 p=argparse.ArgumentParser(description=__doc__); p.add_argument('output',type=pathlib.Path); p.add_argument('--cache',type=pathlib.Path); a=p.parse_args(); prepare(a.output,a.cache)
if __name__=='__main__': main()
