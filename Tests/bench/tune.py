"""Coordinate-descent search of the AI colour constants on half of the reference set."""
import sys, os, json, hashlib, subprocess
from concurrent.futures import ProcessPoolExecutor
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); sys.argv = ['x']
import bench, numpy as np

LIGHT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'Luma', 'Light.h')
GRID = {
    'LM_BLACK_T': [.06, .08, .10, .13, .16], 'LM_BLACK_K': [.3, .5, .7, .9],
    'LM_WHITE_T': [.70, .75, .80, .86, .92], 'LM_WHITE_K': [.3, .5, .7, .9],
    'LM_CON_T': [.40, .50, .55, .62, .70], 'LM_CON_K': [.2, .4, .6],
    'LM_VIB_T': [.08, .12, .15, .19], 'LM_VIB_K': [.5, 1.0, 1.5],
    'LM_WB_WARM_DEAD': [.03, .06, .08, .12], 'LM_WB_COOL_DEAD': [.02, .05, .08, .12],
    'LM_WB_WARM_K': [0, .22, .4, .6], 'LM_WB_COOL_K': [.3, .55, .75, .9],
    'LM_WB_TINT_DEAD': [0, .02, .03, .05], 'LM_WB_TINT_K': [.5, .75, .9],
}
START = {'LM_BLACK_T': .10, 'LM_BLACK_K': .5, 'LM_WHITE_T': .80, 'LM_WHITE_K': .5, 'LM_CON_T': .55, 'LM_CON_K': .4,
         'LM_VIB_T': .15, 'LM_VIB_K': 1.0, 'LM_WB_WARM_DEAD': .08, 'LM_WB_COOL_DEAD': .05, 'LM_WB_WARM_K': .22,
         'LM_WB_COOL_K': .55, 'LM_WB_TINT_DEAD': .03, 'LM_WB_TINT_K': .75}

HERE = os.path.dirname(os.path.abspath(__file__))

def build(params):
    key = hashlib.md5(json.dumps(params, sort_keys=True).encode()).hexdigest()[:10]
    out = f'/tmp/lm_{key}.so'
    if not os.path.exists(out):
        flags = [f'-D{k}={float(v)!r}f' for k, v in params.items()]
        subprocess.run(['gcc', '-O3', '-march=native', '-shared', '-fPIC', f'-DLIGHT="{LIGHT}"', *flags,
                        os.path.join(HERE, 'shim.c'), '-o', out], check=True)
    return out

IMGS = None
def score(args):
    params, half = args
    global IMGS
    if IMGS is None: IMGS = bench.load(256)
    names = sorted(IMGS)[half::2]
    sub = {n: IMGS[n] for n in names}
    rep = bench.summary(bench.evaluate({'x': (bench.Engine(build(params)), 0)}, sub))['x']
    J = 2.5 * rep['identity'] + rep['degraded_mean'] + 2 * max(0, rep.get('identity_warm_light', 0) - 1.0)
    return J, rep

if __name__ == '__main__':
    best = dict(START)
    with ProcessPoolExecutor(2) as pool:
        bJ, brep = score((best, 0))
        print('start', round(bJ, 3), brep, flush=True)
        for sweep in range(2):
            for k, values in GRID.items():
                trials = [dict(best, **{k: v}) for v in values if v != best[k]]
                for p, (J, rep) in zip(trials, pool.map(score, [(t, 0) for t in trials])):
                    if J < bJ - 1e-3: bJ, brep, best = J, rep, p
                print(sweep, k, best[k], round(bJ, 3), flush=True)
        vJ, vrep = score((best, 1))
    print('BEST', json.dumps(best))
    print('train', round(bJ, 3), brep)
    print('validation', round(vJ, 3), vrep)
