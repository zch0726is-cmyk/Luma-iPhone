"""Fit a bounded residual exposure/WB model on CC0 photo crops, never on end-user content."""
import numpy as np,sys,time,hashlib,json
from pathlib import Path
rng=np.random.default_rng(40961)
root=Path(sys.argv[1])
target=Path(__file__).resolve().parents[1]/'Luma'/'ToneWeights.h'
files=sorted(root.glob('*.npy'))
rng.shuffle(files)
# group exact repeats, also near-identical resized frames with matching 64-bit spatial hashes
cache=[];seen=set();groups=[]
for f in files:
    arr=np.load(f,allow_pickle=False)
    y=arr.mean(2).reshape(8,10,8,10).mean((1,3))
    fingerprint=np.packbits(y>np.median(y)).tobytes()
    if fingerprint in seen:continue
    cache.append(arr);seen.add(fingerprint);groups.append(int(f.name[0]))
data=np.stack(cache)
labels=np.array(groups,dtype=np.float32)
n=len(data); test=n//6; train=n-test
assert train>=400
print('sources',n,'train',train,'test',test,flush=True)
def feat(p,portrait):
    r,g,b=p.transpose(2,0,1)
    y=(r*.2126+g*.7152+b*.0722)
    hi=p.max(2);lo=p.min(2)
    def avg(v):return v.mean(1)
    def lit(v):return avg(v*y*y)
    return np.stack([avg(r),avg(g),avg(b),avg(y*y),avg(hi-lo),avg((hi-lo)**2),
            avg(r-g),avg(g-b),avg((r-g)**2),avg((g-b)**2),
            lit(r-g),lit(g-b),avg(hi>.985),avg(lo<.025),
            r.max(1),g.max(1),b.max(1),r.min(1),g.min(1),b.min(1),
            avg(y[:,:48]),avg(y[:,96:]),avg((r-g)*(g-b)),portrait],1).astype(np.float32)
def gains(t):
    a,b,c=t.T
    return np.exp2(np.stack([a+b/2-c/3,a+2*c/3,a-b/2-c/3],1))
def degrade(p,t):
    return (p*gains(t)[:,None,:]).clip(0,1)
def sample(ids,clean=False):
    k=len(ids)
    length=rng.integers(50,81,(k,1))
    def grid():
        return (rng.random((k,1))*(81-length)).astype(int)+((np.arange(12)*2+1)*length)//24
    a=grid();b=grid()
    rgb=data[ids[:,None,None],a[:,:,None],b[:,None,:]].reshape(k,144,3).astype(np.float32)/255
    delta=rng.uniform(-1,1,(k,3)).astype(np.float32)
    delta[rng.random(k)<.16]=0
    if clean:delta[:]=0
    x=np.rint(degrade(rgb,delta*scale)*255)/255
    return feat(x,labels[ids]),-delta,x,rgb
scale=np.array([.43,.34,.24],np.float32)
def build(ids,rep):
    ids=np.tile(ids,rep)
    rng.shuffle(ids)
    A=np.empty((len(ids),24),np.float32);B=np.empty((len(ids),3),np.float32)
    for i in range(0,len(ids),2048):
        f,d,_,_=sample(ids[i:i+2048])
        A[i:i+len(f)]=f;B[i:i+len(f)]=d
    return A,B
rep=max(256,((1100000+train-1)//train))
X,Y=build(np.arange(test,n),rep)
mu=X.mean(0,dtype=np.float64).astype(np.float32);std=X.std(0,dtype=np.float64).clip(.0001).astype(np.float32)
X-=mu;X/=std
X=np.clip(X,-5,5)
def weight(a,b):return rng.normal(0,np.sqrt(1.4/a),(a,b)).astype(np.float32)
P=[weight(24,48),np.zeros(48,np.float32),weight(48,24),np.zeros(24,np.float32),weight(24,3),np.zeros(3,np.float32)]
M=[np.zeros_like(p) for p in P];V=[np.zeros_like(p) for p in P]
def forward(x):
    h=x@P[0]+P[1];h=np.maximum(h,h*.08)
    j=h@P[2]+P[3];j=np.maximum(j,j*.08)
    return h,j,j@P[4]+P[5]
def predict(x):
    return forward(((x-mu)/std).clip(-5,5))[2].clip(-1,1)*scale
print('examples',len(X),flush=True)
step=0
for epoch in range(13):
    loss=0
    idx=rng.permutation(len(X))
    for i in range(0,len(X),2048):
        sl=idx[i:i+2048];x=X[sl];y=Y[sl]
        h,j,out=forward(x);delta=out-y
        loss+=np.abs(delta).sum()
        dz=delta.clip(-.35,.35)/len(x)
        dj=(dz@P[4].T)*np.where(j>0,np.float32(1),np.float32(.08))
        dh=(dj@P[2].T)*np.where(h>0,np.float32(1),np.float32(.08))
        step+=1
        for p,m,v,d in zip(P,M,V,[x.T@dh,dh.sum(0),h.T@dj,dj.sum(0),j.T@dz,dz.sum(0)]):
            m*=.9;m+=.1*d;v*=.999;v+=.001*d*d
            p-=(.002 if epoch<9 else .0006)*m/(1-.9**step)/(np.sqrt(v/(1-.999**step))+1e-7)
    print(epoch,round(float(loss/Y.size),5),flush=True)
def evaluate(indices,clean):
    before=after=0;cnt=0
    for ids in np.array_split(np.tile(indices,3 if clean else 20),8):
        if len(ids)==0:continue
        f,t,x,o=sample(ids,clean)
        q=predict(f)
        q=np.sign(q)*np.maximum(0,np.abs(q)-[.048,.022,.016])*[.65,.68,.68]
        q=np.clip(q,[-.17,-.13,-.095],[.17,.13,.095])
        z=degrade(x,q)
        before+=float(np.abs(x-o).sum());after+=float(np.abs(z-o).sum());cnt+=o.size
    return dict(before=round(before*255/cnt,4),after=round(after*255/cnt,4))
report=dict(unique=n,train=train,test=test,variants=rep,examples=len(X),landscape=int(sum(labels==0)),portrait=int(sum(labels==1)))
for c,name in enumerate(['landscape','portrait']):
    ids=np.flatnonzero(labels[:test]==c)
    report[name+'_holdout']=evaluate(ids,False);report[name+'_clean']=evaluate(ids,True)
print(report,flush=True)
def table(name,a):
    v=[format(float(k),'.8e')+'f' for k in a.flatten()]
    return 'static const float '+name+'['+str(len(v))+'] = {\n'+',\n'.join(','.join(v[i:i+8]) for i in range(0,len(v),8))+'\n};\n'
text='#ifndef LUMA_TONE_WEIGHTS_H\n#define LUMA_TONE_WEIGHTS_H\n'
for name,mat in zip(['lmMu','lmStd','lmW1','lmB1','lmW2','lmB2','lmW3','lmB3'],[mu,std,*P]):text+=table(name,mat)
for name in ('landscape','portrait'):
    r=report[name+'_holdout']
    assert r['after'] < r['before']*.95
target.write_text(text+'#endif\n',encoding='utf8')
Path(__file__).with_name('tone-results.json').write_text(json.dumps(report,indent=2)+'\n',encoding='utf8')
