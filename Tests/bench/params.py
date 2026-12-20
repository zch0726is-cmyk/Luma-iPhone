import os, sys, numpy as np, ctypes
sys.argv=['x']; sys.path.insert(0,os.path.dirname(os.path.abspath(__file__))); import bench
eng=bench.Engine('./light_new.so'); imgs=bench.load(320)
names=['wbWarm','wbGreen','black','whiteLift','contrast','vibrance','sky','horizon','tilt','hconf','golden','snow','haze','foliage','mirror','skyDetail']
def params(img):
    h,w=img.shape[:2]; mw=384; mh=round(h*mw/w)
    small=bench.cv2.resize(img,(mw,mh),interpolation=bench.cv2.INTER_AREA)
    rgba=np.dstack([small,np.full((mh,mw),255,np.uint8)]).copy()
    buf=ctypes.create_string_buffer(eng.size); eng.lib.bench_measure(rgba.ctypes.data,mw,mh,buf)
    return np.frombuffer(buf.raw[19*4:19*4+16*4],np.float32)
if __name__=='__main__':
    kind=sys.argv_kind if hasattr(sys,'argv_kind') else 'identity'
    P=np.array([params(bench.degrade(im,kind)) for im in imgs.values()])
    for i,n in enumerate(names): print(f'{n:10s} mean {P[:,i].mean():+.3f}  p10 {np.percentile(P[:,i],10):+.3f}  p90 {np.percentile(P[:,i],90):+.3f}')
