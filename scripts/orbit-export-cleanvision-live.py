"""Encode a small Core ML neural-network model using Apple's documented protobuf fields.
No external package is required for exporting the already trained weights.
Source: apple/coremltools mlmodel/format/{Model,FeatureTypes,NeuralNetwork}.proto.
Runtime compilation and execution must be verified on Apple hardware.
"""
import json, struct, pathlib, sys

def varint(n):
 if n<0: raise ValueError(n)
 result=bytearray()
 while n>127: result.append((n&127)|128); n>>=7
 result.append(n); return bytes(result)
def v(field,n): return varint(field<<3)+varint(n)
def b(field,x):
 if isinstance(x,str): x=x.encode()
 return varint((field<<3)|2)+varint(len(x))+x
def flatten(x):
 if isinstance(x,list):
  for y in x: yield from flatten(y)
 else: yield float(x)
def weights(x):
 vals=list(flatten(x)); return b(1,struct.pack('<'+str(len(vals))+'f',*vals))
def conv(w,bias,cin,cout):
 assert len(list(flatten(w)))==cin*cout*9 and len(bias)==cout
 return v(1,cout)+v(2,cin)+v(10,1)+b(20,b'\x03\x03')+b(30,b'\x01\x01')+b(40,b'\x01\x01')+b(51,b'')+v(70,1)+b(90,weights(w))+b(91,weights(bias))
def layer(name,src,dst,field,params): return b(1,name)+b(2,src)+b(3,dst)+b(field,params)
def feature(name): return b(1,name)+b(3,b(5,b(1,varint(1)+varint(360)+varint(640))+v(2,65568)))
def encode(report):
 w1,b1,w2,b2=report['weights']
 net=b(1,layer('conv1','luma','features',100,conv(w1,b1,1,8)))+b(1,layer('relu','features','positive',130,b(10,b'')))+b(1,layer('conv2','positive','residual',100,conv(w2,b2,8,1)))
 description=b(1,feature('luma'))+b(10,feature('residual'))+b(100,b(1,'ORBIT CleanVision Live CNN v1 640x360, raw residual multiplied by 16, synthetic training only')+b(2,'1.0'))
 return v(1,3)+b(2,description)+b(500,net)
if __name__=='__main__':
 src=pathlib.Path(sys.argv[1]); dest=pathlib.Path(sys.argv[2]); dest.write_bytes(encode(json.loads(src.read_text())))
