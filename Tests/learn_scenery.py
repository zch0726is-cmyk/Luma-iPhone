"""Run from a data folder containing calibration/, scenery/ (80x80 RGB npy) and scenic.json."""
from pathlib import Path
import numpy as np,json
home=Path(__file__).resolve().parents[1]
rng=np.random.default_rng(40961)
meta=json.loads(Path('scenic.json').read_text())
photos=[];groups=[];seen=set();persons=[];ratings=[]
def read(folder):
    files=sorted(Path(folder).glob('*.npy'));rng.shuffle(files)
    for f in files:
        a=np.load(f,allow_pickle=False)
        y=a.mean(2).reshape(8,10,8,10).mean((1,3))
        key=np.packbits(y>np.median(y)).tobytes()
        if key in seen:continue
        seen.add(key)
        g,score,_=meta.get(f.stem[2:],(-1,0,1))
        photos.append(a);persons.append(int(f.name[0]));groups.append(g);ratings.append(score)
read('calibration')
old=len(photos)
read('scenery')
n=len(photos)
ids=np.arange(n)
test=(ids<old//6)|((ids>=old)&((ids-old)%6==0))
train=ids[~test]
scene=np.array(groups);face=np.array(persons);ratings=np.array(ratings)
data=np.stack(photos)
print(n,old,len(train),np.bincount(scene+1),flush=True)
# 16x16 cell centres. Texture and colour by height; bright-channel evidence over the whole frame.
def features(p,f):
    r,g,b=p.transpose(2,0,1)
    y=.2126*r+.7152*g+.0722*b
    sat=p.max(2)-p.min(2)
    def bands(z):return z.reshape(len(z),4,64).mean(2)
    d=abs(y-np.roll(y,1,axis=1));d[:,::16]=0
    top=p.max(1)
    rel=np.partition(p,251,axis=1)[:,251]
    a=np.column_stack([bands(z) for z in [r,g,b,y*y,sat,d,(g-r)*(g-b), (b-r)*y]])
    return np.column_stack([a,top,rel,p.min(1),(p>.98).mean(1),p.mean(1),(p*p).mean(1),f]).astype('f')
def suffix(args):
    i=np.arange(16)*2+1
    return data[args[:,None,None],(i*80//32)[None,:,None],(i*80//32)[None,None,:]].reshape(-1,256,3).astype('f')/255
def fit(x,y,width,epochs,classification):
    mu=x.mean(0,dtype='d').astype('f');sd=x.std(0,dtype='d').clip(.0001).astype('f')
    x=((x-mu)/sd).clip(-5,5)
    params=[]
    def layer(a,b):params.extend([rng.normal(0,(1.55/a)**.5,(a,b)).astype('f'),np.zeros(b,'f')])
    layer(x.shape[1],width);layer(width,width//2);layer(width//2,y.shape[1])
    m=[0]*6;v=[0]*6;step=0
    def forward(a):
        h=a@params[0]+params[1];h=np.maximum(h,h*.08)
        j=h@params[2]+params[3];j=np.maximum(j,j*.08)
        return h,j,j@params[4]+params[5]
    batch=128 if classification else 1024
    for ep in range(epochs):
        order=rng.permutation(len(x))
        for off in range(0,len(x),batch):
            ii=order[off:off+batch];a=x[ii];b=y[ii]
            h,j,z=forward(a)
            if classification:
                t=np.exp(z-z.max(1,keepdims=True))
                dz=t/t.sum(1,keepdims=True)-b
            else:dz=(z-b).clip(-.20,.20)
            dz/=len(a)
            dj=(dz@params[4].T)*np.where(j>0,np.float32(1),np.float32(.08))
            dh=(dj@params[2].T)*np.where(h>0,np.float32(1),np.float32(.08))
            step+=1
            for k,d in enumerate([a.T@dh,dh.sum(0),h.T@dj,dj.sum(0),j.T@dz,dz.sum(0)]):
                m[k]=.9*m[k]+.1*d;v[k]=.999*v[k]+.001*d*d
                params[k]-=(.002 if ep<epochs*.78 else .00055)*m[k]/(1-.9**step)/(np.sqrt(v[k]/(1-.999**step))+1e-7)
    return [mu,sd,*params],lambda a:forward(((a-mu)/sd).clip(-5,5))[2]
def export(prefix,weights):
    for name,x in zip(['Mean','Std','W1','B1','W2','B2','W3','B3'],weights):
        vals=[format(float(k),'.8e')+'f' for k in x.ravel()]
        yield 'static const float '+prefix+name+'['+str(len(vals))+']={\n'+',\n'.join(','.join(vals[j:j+8]) for j in range(0,len(vals),8))+'\n};\n'
def crop(batch,edge):
    m=len(batch)
    length=rng.integers(edge,81,(m,1))
    def grid():return (rng.random((m,1))*(81-length)).astype(int)+((np.arange(16)*2+1)*length)//32
    i,j=grid(),grid()
    return data[batch[:,None,None],i[:,:,None],j[:,None,:]].reshape(-1,256,3).astype('f')/255
valid=(scene>=0)&(face==0)
a=ids[valid&~test];b=ids[valid&test]
u=np.tile(a,8)
z=np.concatenate([features(crop(q,68),face[q])[:,:50] for q in np.array_split(u,28)])
weights,predict=fit(z,np.eye(5,dtype='f')[scene[u]]*.94+.012,32,14,True)
scores=predict(features(suffix(b),face[b])[:,:50])
t=np.exp(scores-scores.max(1,keepdims=True));prob=t/t.sum(1,keepdims=True)
right=scores.argmax(1)==scene[b];confident=prob.max(1)>.65
# Per class layout prior from the vertical centre of local luminance changes in stronger photos.
centres=[]
for k in range(5):
    sel=a[(scene[a]==k)&(ratings[a]>=6)]
    if len(sel)<20:sel=a[scene[a]==k]
    y=suffix(sel).reshape(-1,16,16,3)@[.2126,.7152,.0722]
    ed=np.abs(np.diff(y,axis=2)).mean(2)+.005
    centres.append(float(np.median((ed@((np.arange(16)+.5)/16))/ed.sum(1))))
report=dict(total=n,new=n-old,scene_train=len(a),scene_check=len(b),class_counts=np.bincount(scene[b]).tolist(),accuracy=float(right.mean()),majority=float(np.bincount(scene[b]).max()/len(b)),confident=int(confident.sum()),precise=float(right[confident].mean()),centres=centres)
print(report,flush=True)
text=''.join(export('view',weights))
text+='static const float viewCentres[5]={'+','.join('%.8ff'%k for k in centres)+'};\n'
# Neutral examples carry extra weight. Mixed scene brightness, WB and gamma perturbations.
u=np.tile(train,100);rng.shuffle(u)
x=np.empty((len(u),51),'f');y=np.empty((len(u),3),'f')
for i in range(0,len(u),1024):
    q=u[i:i+1024];m=len(q);p=crop(q,48)
    delta=rng.uniform(-1,1,(m,3)).astype('f');delta[rng.random(m)<.34]=0
    e,w,v=(delta*np.array([.43,.34,.24],'f')).T
    gains=np.exp2(np.stack([e+w/2-v/3,e+2*v/3,e-w/2-v/3],1))
    inp=np.rint((p*gains[:,None,:]).clip(0,1)*255)/255
    x[i:i+m]=features(inp,face[q]);y[i:i+m]=-delta
print('training',len(x),flush=True)
weights,predict=fit(x,y,48,17,False)
text+=''.join(export('natural',weights))
report['color_variants']=len(u)
v=np.arange(256)%144
p=np.stack([v+55,v+72,v+34],1).astype('f')[None]/255
report['fixture']=predict(features(p,np.array([0])))[0].tolist()
print(report,flush=True)
(home/'Luma/ScenicWeights.h').write_text('#ifndef LUMA_SCENIC\n#define LUMA_SCENIC\n'+text+'#endif\n')
(home/'Tests/scenic-results.json').write_text(json.dumps(report,indent=2)+'\n')
